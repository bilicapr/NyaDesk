use std::io::{Error, ErrorKind, Result};

use openh264::encoder::{
    BitRate, Complexity, Encoder, EncoderConfig, FrameRate, FrameType, RateControlMode, UsageType,
    VuiConfig,
};
use openh264::formats::YUVSource;
use openh264::{OpenH264API, Timestamp, nal_units};

use crate::frame::{ColorRange, ColorSpace, Frame, FrameData};

pub const MAX_WIDTH: u32 = 3840;
pub const MAX_HEIGHT: u32 = 2160;

/// Video codec produced by [`H264Encoder`]. HEVC requires a hardware encoder;
/// software output is always H.264.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Codec {
    H264,
    Hevc,
}

impl Codec {
    /// Wire `CODEC_ID` packed into bits 3..4 of the 30-byte video header `flags`.
    #[inline]
    pub const fn wire_id(self) -> u8 {
        match self {
            Self::H264 => 1,
            Self::Hevc => 2,
        }
    }
}

enum Backend {
    Software(Encoder),
    #[cfg(windows)]
    Nvenc(crate::encode::nvenc::NvencEncoder),
    #[cfg(windows)]
    FfmpegHw(crate::encode::ffmpeg_hw::FfmpegHwEncoder),
}

pub struct H264Encoder {
    backend: Backend,
    last_dimensions: Option<(u32, u32)>,
    request_idr: bool,
    hardware: bool,
    bitrate_bps: u32,
    fps: u32,
    codec: Codec,
    sw_y: Vec<u8>,
    sw_u: Vec<u8>,
    sw_v: Vec<u8>,
    #[cfg(windows)]
    readback_y: Vec<u8>,
    #[cfg(windows)]
    readback_uv: Vec<u8>,
}

#[derive(Debug)]
pub struct AccessUnit {
    pub annex_b: Vec<u8>,
    pub keyframe: bool,
    pub has_config: bool,
    pub codec: Codec,
    pub color_space: ColorSpace,
    pub color_range: ColorRange,
    pub width: u32,
    pub height: u32,
    pub screen: u8,
    pub pts_us: u64,
    pub seq: u64,
}

impl H264Encoder {
    pub fn new(bitrate_bps: u32, fps: u32) -> Result<Self> {
        Self::new_with_codec(bitrate_bps, fps, Codec::H264)
    }

    pub fn new_with_codec(bitrate_bps: u32, fps: u32, codec: Codec) -> Result<Self> {
        Self::new_with_size(bitrate_bps, fps, codec, None)
    }

    /// Creates an encoder, optionally passing the initial frame dimensions so
    /// FFmpeg hardware backends open directly at the real size without a
    /// throwaway 640×360 probe open.
    pub fn new_with_size(
        bitrate_bps: u32,
        fps: u32,
        codec: Codec,
        initial_size: Option<(u32, u32)>,
    ) -> Result<Self> {
        if bitrate_bps == 0 || bitrate_bps > i32::MAX as u32 || !(1..=240).contains(&fps) {
            return Err(invalid(
                "H.264 requires a positive i32 bitrate and 1–240 fps",
            ));
        }
        // Hardware first: NVENC -> Intel QSV -> AMD AMF -> Windows MediaFoundation
        // Hardware MFT; NYADESK_ENCODER=software|nvenc|qsv|amf|mf overrides.
        #[cfg(windows)]
        {
            let override_enc = std::env::var("NYADESK_ENCODER").ok();
            let pref = override_enc.as_deref();
            if pref != Some("software") {
                if pref.is_none() || pref == Some("nvenc") {
                    match crate::encode::nvenc::NvencEncoder::new(bitrate_bps, fps, codec) {
                        Ok(encoder) => {
                            return Ok(Self {
                                backend: Backend::Nvenc(encoder),
                                last_dimensions: None,
                                request_idr: false,
                                hardware: true,
                                bitrate_bps,
                                fps,
                                codec,
                                sw_y: Vec::new(),
                                sw_u: Vec::new(),
                                sw_v: Vec::new(),
                                readback_y: Vec::new(),
                                readback_uv: Vec::new(),
                            });
                        }
                        Err(error) => eprintln!("[nvenc] unavailable: {error}"),
                    }
                }
                if pref != Some("nvenc") {
                    let ff_pref = match pref {
                        Some("qsv") | Some("amf") | Some("mf") => pref,
                        _ => None,
                    };
                    match crate::encode::ffmpeg_hw::FfmpegHwEncoder::new_with_size(
                        bitrate_bps,
                        fps,
                        codec,
                        ff_pref,
                        initial_size,
                    ) {
                        Ok(encoder) => {
                            return Ok(Self {
                                backend: Backend::FfmpegHw(encoder),
                                last_dimensions: None,
                                request_idr: false,
                                hardware: true,
                                bitrate_bps,
                                fps,
                                codec,
                                sw_y: Vec::new(),
                                sw_u: Vec::new(),
                                sw_v: Vec::new(),
                                readback_y: Vec::new(),
                                readback_uv: Vec::new(),
                            });
                        }
                        Err(error) => eprintln!("[ffmpeg-hw] unavailable: {error}"),
                    }
                }
            }
        }
        #[cfg(not(windows))]
        let _ = initial_size;
        let encoder = open_software(bitrate_bps, fps)?;
        Ok(Self {
            backend: Backend::Software(encoder),
            last_dimensions: None,
            request_idr: false,
            hardware: false,
            bitrate_bps,
            fps,
            codec: Codec::H264,
            sw_y: Vec::new(),
            sw_u: Vec::new(),
            sw_v: Vec::new(),
            #[cfg(windows)]
            readback_y: Vec::new(),
            #[cfg(windows)]
            readback_uv: Vec::new(),
        })
    }

    /// Codec actually produced (HEVC falls back to H.264 without hardware encoding).
    pub fn codec(&self) -> Codec {
        self.codec
    }

    /// Short backend label for diagnostics ("NVENC", "QSV", "AMF", "MF", "OpenH264").
    pub fn backend_name(&self) -> &'static str {
        match &self.backend {
            #[cfg(windows)]
            Backend::Nvenc(_) => "NVENC",
            #[cfg(windows)]
            Backend::FfmpegHw(enc) => enc.backend_name(),
            Backend::Software(_) => "OpenH264",
        }
    }

    /// True when the encoder can consume zero-copy `FrameData::D3d11Nv12` directly.
    pub fn prefers_d3d11(&self) -> bool {
        self.hardware
    }

    /// True when the encoder is software OpenH264 and prefers direct I420 input.
    pub fn prefers_i420(&self) -> bool {
        !self.hardware
    }

    /// Bitrate the backend is actually running with. NVENC reconfigures its
    /// session live and software OpenH264 is reported as `bitrate_bps`, while
    /// AMF/MF report the value their context was opened with: they ignore
    /// in-place rate-control writes and only catch up on the next rebuild.
    pub fn applied_bitrate_bps(&self) -> u32 {
        match &self.backend {
            #[cfg(windows)]
            Backend::Nvenc(encoder) => encoder.applied_bitrate_bps(),
            #[cfg(windows)]
            Backend::FfmpegHw(encoder) => encoder.applied_bitrate_bps(),
            Backend::Software(_) => self.bitrate_bps,
        }
    }
}

fn open_software(bitrate_bps: u32, fps: u32) -> Result<Encoder> {
    let threads = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1)
        .clamp(1, 8) as u16;
    let config = EncoderConfig::new()
        .usage_type(UsageType::CameraVideoRealTime)
        .rate_control_mode(RateControlMode::Bitrate)
        .bitrate(BitRate::from_bps(bitrate_bps))
        .max_frame_rate(FrameRate::from_hz(fps as f32))
        .complexity(Complexity::Low)
        .num_threads(threads)
        .skip_frames(false)
        .scene_change_detect(false)
        .adaptive_quantization(false)
        .background_detection(false)
        .long_term_reference(false)
        .vui(VuiConfig::bt601());
    Encoder::with_api_config(OpenH264API::from_source(), config).map_err(Error::other)
}

impl H264Encoder {
    /// True when the encoder runs on the GPU.
    pub fn is_hardware(&self) -> bool {
        self.hardware
    }

    /// Updates bitrate and target FPS live without tearing down the GPU session.
    pub fn reconfigure(&mut self, bitrate_bps: u32, fps: u32) -> Result<()> {
        if bitrate_bps == 0 || bitrate_bps > i32::MAX as u32 || !(1..=240).contains(&fps) {
            return Err(invalid(
                "H.264 requires a positive i32 bitrate and 1–240 fps",
            ));
        }
        if self.bitrate_bps == bitrate_bps && self.fps == fps {
            return Ok(());
        }
        let fps_changed = self.fps != fps;
        let prev_bps = self.bitrate_bps;
        self.bitrate_bps = bitrate_bps;
        self.fps = fps;
        if fps_changed {
            self.request_idr = true;
        }
        match &mut self.backend {
            #[cfg(windows)]
            Backend::Nvenc(encoder) => {
                encoder.reconfigure(bitrate_bps, fps);
                Ok(())
            }
            #[cfg(windows)]
            Backend::FfmpegHw(encoder) => {
                encoder.reconfigure(bitrate_bps, fps);
                Ok(())
            }
            Backend::Software(_) => {
                // Only recreate OpenH264 when FPS changes or bitrate delta >= 15%
                // to avoid unnecessary resets on small ABR adjustments.
                let delta = bitrate_bps.abs_diff(prev_bps);
                if fps_changed || delta * 100 >= prev_bps * 15 {
                    self.backend = Backend::Software(open_software(bitrate_bps, fps)?);
                    self.last_dimensions = None;
                    self.request_idr = true;
                }
                Ok(())
            }
        }
    }

    /// Requests an IDR on the next encoded frame.
    pub fn force_intra_frame(&mut self) {
        self.request_idr = true;
        #[cfg(windows)]
        match &mut self.backend {
            Backend::Nvenc(encoder) => encoder.force_intra_frame(),
            Backend::FfmpegHw(encoder) => encoder.force_intra_frame(),
            Backend::Software(_) => {}
        }
    }

    /// Encodes one D3D11 NV12, CPU NV12, or I420 frame.
    pub fn encode(&mut self, frame: &Frame) -> Result<Option<AccessUnit>> {
        let dimensions = (frame.width, frame.height);
        if frame.width > MAX_WIDTH || frame.height > MAX_HEIGHT {
            return Err(invalid(
                "H.264 input exceeds 3840×2160; scale it before encoding",
            ));
        }
        if frame.width == 0
            || frame.height == 0
            || !frame.width.is_multiple_of(2)
            || !frame.height.is_multiple_of(2)
        {
            return Err(invalid("H.264 input needs positive, even dimensions"));
        }
        let (width, height) = (frame.width as usize, frame.height as usize);
        match &frame.data {
            FrameData::I420 { strides, planes } => {
                for (i, (row_width, rows)) in [
                    (width, height),
                    (width / 2, height / 2),
                    (width / 2, height / 2),
                ]
                .into_iter()
                .enumerate()
                {
                    let stride = strides[i];
                    let required = stride.checked_mul(rows);
                    if stride < row_width
                        || stride > i32::MAX as usize
                        || required.is_none_or(|n| planes[i].len() < n)
                    {
                        return Err(invalid(
                            "I420 plane is shorter than its declared layout or has invalid stride",
                        ));
                    }
                }
            }
            FrameData::Nv12 {
                y_stride,
                uv_stride,
                y,
                uv,
            } => {
                if *y_stride < width
                    || *uv_stride < width
                    || y_stride.checked_mul(height).is_none_or(|n| y.len() < n)
                    || uv_stride
                        .checked_mul(height / 2)
                        .is_none_or(|n| uv.len() < n)
                {
                    return Err(invalid(
                        "NV12 plane is shorter than its declared layout or has invalid stride",
                    ));
                }
            }
            #[cfg(windows)]
            FrameData::D3d11Nv12 { .. } => {}
            _ => return Err(invalid("H.264 input must be D3D11 NV12, NV12, or I420")),
        }

        #[cfg(windows)]
        let mut hw_failed = false;
        #[cfg(windows)]
        if let Backend::Nvenc(encoder) = &mut self.backend {
            match encoder.encode(frame) {
                Ok(unit) => {
                    if unit.keyframe {
                        self.request_idr = false;
                    }
                    let has_config = has_config_nal(self.codec, &unit.annex_b);
                    return Ok(Some(AccessUnit {
                        annex_b: unit.annex_b,
                        keyframe: unit.keyframe,
                        has_config,
                        codec: self.codec,
                        color_space: frame.color_space,
                        color_range: frame.color_range,
                        width: frame.width,
                        height: frame.height,
                        screen: frame.screen,
                        pts_us: frame.pts_us,
                        seq: frame.seq,
                    }));
                }
                Err(error) => {
                    eprintln!("[nvenc] encode failed: {error}");
                    hw_failed = true;
                }
            }
        } else if let Backend::FfmpegHw(encoder) = &mut self.backend {
            match encoder.encode(frame) {
                Ok(Some(unit)) => {
                    if unit.keyframe {
                        self.request_idr = false;
                    }
                    let has_config = has_config_nal(self.codec, &unit.annex_b);
                    return Ok(Some(AccessUnit {
                        annex_b: unit.annex_b,
                        keyframe: unit.keyframe,
                        has_config,
                        codec: self.codec,
                        color_space: frame.color_space,
                        color_range: frame.color_range,
                        width: frame.width,
                        height: frame.height,
                        screen: frame.screen,
                        pts_us: unit.pts_us,
                        seq: frame.seq,
                    }));
                }
                Ok(None) => return Ok(None),
                Err(error) => {
                    eprintln!("[ffmpeg-hw] encode failed: {error}");
                    hw_failed = true;
                }
            }
        }
        // A hardware encode failure at runtime drops to OpenH264 for the
        // rest of the session instead of tearing the stream down.
        #[cfg(windows)]
        if hw_failed {
            self.backend = Backend::Software(open_software(self.bitrate_bps, self.fps)?);
            self.hardware = false;
            self.codec = Codec::H264;
            self.request_idr = true;
            return self.encode(frame);
        }

        let (strides, y_slice, u_slice, v_slice): ([usize; 3], &[u8], &[u8], &[u8]) =
            match &frame.data {
                FrameData::I420 { strides, planes } => {
                    if strides[1] != strides[2] {
                        return Err(invalid("OpenH264 requires matching U and V strides"));
                    }
                    (*strides, &planes[0], &planes[1], &planes[2])
                }
                FrameData::Nv12 { .. } => {
                    crate::convert::nv12_to_i420_into(
                        frame,
                        &mut self.sw_y,
                        &mut self.sw_u,
                        &mut self.sw_v,
                    )?;
                    let cw = width / 2;
                    ([width, cw, cw], &self.sw_y, &self.sw_u, &self.sw_v)
                }
                #[cfg(windows)]
                FrameData::D3d11Nv12 { surface } => {
                    surface.readback_nv12(
                        frame.width,
                        frame.height,
                        &mut self.readback_y,
                        &mut self.readback_uv,
                    )?;
                    let tmp = Frame {
                        width: frame.width,
                        height: frame.height,
                        screen: frame.screen,
                        pts_us: frame.pts_us,
                        seq: frame.seq,
                        color_space: frame.color_space,
                        color_range: frame.color_range,
                        data: FrameData::Nv12 {
                            y_stride: width,
                            uv_stride: width,
                            y: std::mem::take(&mut self.readback_y),
                            uv: std::mem::take(&mut self.readback_uv),
                        },
                    };
                    let res = crate::convert::nv12_to_i420_into(
                        &tmp,
                        &mut self.sw_y,
                        &mut self.sw_u,
                        &mut self.sw_v,
                    );
                    if let FrameData::Nv12 { y, uv, .. } = tmp.data {
                        self.readback_y = y;
                        self.readback_uv = uv;
                    }
                    res?;
                    let cw = width / 2;
                    ([width, cw, cw], &self.sw_y, &self.sw_u, &self.sw_v)
                }
                _ => return Err(invalid("H.264 input must be D3D11 NV12, NV12, or I420")),
            };

        let Backend::Software(software) = &mut self.backend else {
            return Err(Error::other("hardware backend unavailable on this platform"));
        };
        if self.request_idr && self.last_dimensions == Some(dimensions) {
            software.force_intra_frame();
        }
        let source = I420Slice {
            width,
            height,
            strides,
            y: y_slice,
            u: u_slice,
            v: v_slice,
        };
        let bitstream = software
            .encode_at(&source, Timestamp::from_millis(frame.pts_us / 1_000))
            .map_err(Error::other)?;
        self.last_dimensions = Some(dimensions);
        let frame_type = bitstream.frame_type();
        if frame_type == FrameType::Skip {
            return Ok(None);
        }
        if frame_type == FrameType::Invalid {
            return Err(Error::other("OpenH264 returned an invalid frame"));
        }
        let annex_b = bitstream.to_vec();
        if annex_b.is_empty() {
            return Ok(None);
        }
        let has_config = has_config_nal(Codec::H264, &annex_b);
        if frame_type == FrameType::IDR {
            self.request_idr = false;
        }
        Ok(Some(AccessUnit {
            annex_b,
            keyframe: matches!(frame_type, FrameType::IDR | FrameType::I),
            has_config,
            codec: Codec::H264,
            color_space: frame.color_space,
            color_range: frame.color_range,
            width: frame.width,
            height: frame.height,
            screen: frame.screen,
            pts_us: frame.pts_us,
            seq: frame.seq,
        }))
    }
}

fn has_config_nal(codec: Codec, annex_b: &[u8]) -> bool {
    nal_units(annex_b).any(|nal| {
        let header = if nal.starts_with(&[0, 0, 0, 1]) { 4 } else { 3 };
        let Some(&byte) = nal.get(header) else {
            return false;
        };
        match codec {
            Codec::H264 => matches!(byte & 0x1f, 7 | 8),
            Codec::Hevc => matches!((byte >> 1) & 0x3f, 32 | 33 | 34),
        }
    })
}

struct I420Slice<'a> {
    width: usize,
    height: usize,
    strides: [usize; 3],
    y: &'a [u8],
    u: &'a [u8],
    v: &'a [u8],
}

impl YUVSource for I420Slice<'_> {
    fn dimensions(&self) -> (usize, usize) {
        (self.width, self.height)
    }
    fn strides(&self) -> (usize, usize, usize) {
        self.strides.into()
    }
    fn y(&self) -> &[u8] {
        self.y
    }
    fn u(&self) -> &[u8] {
        self.u
    }
    fn v(&self) -> &[u8] {
        self.v
    }
}

fn invalid(message: &'static str) -> Error {
    Error::new(ErrorKind::InvalidInput, message)
}

#[cfg(test)]
mod tests {
    use super::*;

    pub(crate) fn padded_i420() -> Frame {
        Frame {
            width: 64,
            height: 32,
            screen: 0,
            pts_us: 33_000,
            seq: 7,
            color_space: ColorSpace::Bt601,
            color_range: ColorRange::Limited,
            data: FrameData::I420 {
                strides: [80, 40, 40],
                planes: [vec![135; 80 * 32], vec![128; 40 * 16], vec![128; 40 * 16]],
            },
        }
    }

    #[test]
    fn emits_annex_b_idr_with_parameters_after_request() {
        let mut encoder = H264Encoder::new(500_000, 30).unwrap();
        let mut frame = padded_i420();
        encoder.force_intra_frame();
        let first = encoder.encode(&frame).unwrap().unwrap();
        assert!(first.keyframe && first.has_config);
        assert_eq!((first.seq, first.pts_us), (7, 33_000));
        assert_eq!(first.codec, Codec::H264);
        frame.seq += 1;
        frame.pts_us += 33_000;
        assert!(!encoder.encode(&frame).unwrap().unwrap().keyframe);
        frame.seq += 1;
        frame.pts_us += 33_000;
        encoder.force_intra_frame();
        let idr = encoder.encode(&frame).unwrap().unwrap();
        assert!(idr.keyframe && idr.has_config);
        assert!(nal_units(&idr.annex_b).any(|nal| {
            nal.iter()
                .copied()
                .find(|&b| b > 1)
                .is_some_and(|b| b & 0x1f == 5)
        }));
    }

    #[test]
    fn rejects_dimensions_outside_contract() {
        let mut encoder = H264Encoder::new(500_000, 30).unwrap();
        let mut frame = padded_i420();
        frame.height = 2162;
        assert!(
            encoder
                .encode(&frame)
                .unwrap_err()
                .to_string()
                .contains("3840×2160")
        );
        frame.height = 31;
        assert_eq!(
            encoder.encode(&frame).unwrap_err().kind(),
            ErrorKind::InvalidInput
        );
    }

    #[cfg(windows)]
    #[test]
    fn ffmpeg_hw_and_software_1920x1200_nv12_roundtrip() {
        use crate::decode::h264::H264Decoder;
        use std::time::Instant;

        let (w, h) = (1920u32, 1200u32);
        let y_len = (w * h) as usize;
        let uv_len = (w * h / 2) as usize;
        let mut frame = Frame {
            width: w,
            height: h,
            screen: 0,
            pts_us: 0,
            seq: 0,
            color_space: ColorSpace::Bt709,
            color_range: ColorRange::Limited,
            data: FrameData::Nv12 {
                y_stride: w as usize,
                uv_stride: w as usize,
                y: vec![96u8; y_len],
                uv: vec![128u8; uv_len],
            },
        };

        for pref in ["amf", "mf", "qsv"] {
            let t_open = Instant::now();
            let Ok(mut hw) = crate::encode::ffmpeg_hw::FfmpegHwEncoder::new_with_size(
                8_000_000,
                60,
                Codec::H264,
                Some(pref),
                Some((w, h)),
            ) else {
                eprintln!("[bench] {pref} not available on this host, skipping");
                continue;
            };
            let mut dec = H264Decoder::new().unwrap();
            let mut got_units = 0usize;
            let mut got_decoded = 0usize;
            let mut enc_time = std::time::Duration::ZERO;
            let mut dec_time = std::time::Duration::ZERO;
            hw.force_intra_frame();
            let warmup = hw.encode(&frame).unwrap();
            let open_ms = t_open.elapsed().as_secs_f64() * 1000.0;
            if let Some(u) = warmup {
                assert!(u.keyframe, "{pref} first unit must be keyframe");
                assert!(
                    has_config_nal(Codec::H264, &u.annex_b),
                    "{pref} first keyframe must include SPS/PPS"
                );
                let _ = dec.decode_yuv(&u.annex_b).unwrap();
            }
            for i in 1..61u64 {
                frame.seq = i;
                frame.pts_us = i * 16_666;
                if let FrameData::Nv12 { y, .. } = &mut frame.data {
                    let stripe = ((i as usize * 37) % (h as usize - 64)) * w as usize;
                    y[stripe..stripe + w as usize * 32].fill(((i * 19) & 0xff) as u8);
                }
                let te = Instant::now();
                if let Some(unit) = hw.encode(&frame).unwrap() {
                    enc_time += te.elapsed();
                    got_units += 1;
                    let td = Instant::now();
                    if dec.decode_yuv(&unit.annex_b).unwrap().is_some() {
                        got_decoded += 1;
                    }
                    dec_time += td.elapsed();
                } else {
                    enc_time += te.elapsed();
                }
            }
            let enc_s = enc_time.as_secs_f64().max(0.0001);
            let dec_s = dec_time.as_secs_f64().max(0.0001);
            eprintln!(
                "[bench] {} 1920x1200: open={:.0}ms | enc={:.1} fps ({:.2} ms/f, {} units) | dec={:.1} fps ({:.2} ms/f, {} ok)",
                hw.backend_name(),
                open_ms,
                got_units as f64 / enc_s,
                (enc_s * 1000.0) / got_units.max(1) as f64,
                got_units,
                got_decoded as f64 / dec_s,
                (dec_s * 1000.0) / got_decoded.max(1) as f64,
                got_decoded,
            );
            assert!(got_units >= 55, "{pref} produced too few units: {got_units}");
            assert!(
                got_decoded >= 50,
                "{pref} decoded too few frames: {got_decoded}"
            );
        }
    }
}
