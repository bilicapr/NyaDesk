use std::io::{Error, ErrorKind, Result};

use openh264::encoder::{
    BitRate, Complexity, Encoder, EncoderConfig, FrameRate, FrameType, RateControlMode, UsageType,
    VuiConfig,
};
use openh264::formats::YUVSource;
use openh264::{OpenH264API, Timestamp, nal_units};

use crate::frame::{Frame, FrameData};

pub const MAX_WIDTH: u32 = 3840;
pub const MAX_HEIGHT: u32 = 2160;

/// Video codec produced by [`H264Encoder`]. HEVC requires a hardware encoder;
/// software output is always H.264.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Codec {
    H264,
    Hevc,
}

enum Backend {
    Software(Encoder),
    #[cfg(windows)]
    Nvenc(crate::encode::nvenc::NvencEncoder),
}

pub struct H264Encoder {
    backend: Backend,
    last_dimensions: Option<(u32, u32)>,
    request_idr: bool,
    hardware: bool,
    bitrate_bps: u32,
    fps: u32,
    codec: Codec,
}

#[derive(Debug)]
pub struct AccessUnit {
    pub annex_b: Vec<u8>,
    pub keyframe: bool,
    pub has_config: bool,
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
        if bitrate_bps == 0 || bitrate_bps > i32::MAX as u32 || !(1..=240).contains(&fps) {
            return Err(invalid(
                "H.264 requires a positive i32 bitrate and 1–240 fps",
            ));
        }
        // Hardware first (NVENC); NYADESK_ENCODER=software forces the
        // OpenH264 path, and any NVENC init failure falls back automatically.
        #[cfg(windows)]
        if std::env::var("NYADESK_ENCODER").as_deref() != Ok("software") {
            match crate::encode::nvenc::NvencEncoder::new(bitrate_bps, fps, codec) {
                Ok(encoder) => return Ok(Self {
                    backend: Backend::Nvenc(encoder),
                    last_dimensions: None,
                    request_idr: false,
                    hardware: true,
                    bitrate_bps,
                    fps,
                    codec,
                }),
                Err(error) => eprintln!("[nvenc] unavailable: {error}"),
            }
        }
        let encoder = open_software(bitrate_bps, fps)?;
        Ok(Self {
            backend: Backend::Software(encoder),
            last_dimensions: None,
            request_idr: false,
            hardware: false,
            bitrate_bps,
            fps,
            codec: Codec::H264,
        })
    }

    /// Codec actually produced (HEVC falls back to H.264 without NVENC).
    pub fn codec(&self) -> Codec {
        self.codec
    }
}

fn open_software(bitrate_bps: u32, fps: u32) -> Result<Encoder> {
        let config = EncoderConfig::new()
            .usage_type(UsageType::ScreenContentRealTime)
            .rate_control_mode(RateControlMode::Bitrate)
            .bitrate(BitRate::from_bps(bitrate_bps))
            .max_frame_rate(FrameRate::from_hz(fps as f32))
            .complexity(Complexity::Low)
            .num_threads(1)
            .skip_frames(true)
            .scene_change_detect(true)
            .adaptive_quantization(false)
            .background_detection(false)
            .long_term_reference(false)
            .vui(VuiConfig::bt601());
        Encoder::with_api_config(OpenH264API::from_source(), config).map_err(Error::other)
}

impl H264Encoder {
    /// True when the encoder runs on the GPU (NVENC).
    pub fn is_hardware(&self) -> bool {
        self.hardware
    }

    /// Requests an IDR on the next encoded frame. The initial frame and size
    /// changes already produce an IDR via OpenH264.
    pub fn force_intra_frame(&mut self) {
        self.request_idr = true;
        #[cfg(windows)]
        if let Backend::Nvenc(encoder) = &mut self.backend {
            encoder.force_intra_frame();
        }
    }

    /// Encodes one I420 frame. The caller must scale or pad to an even size
    /// within 3840×2160. `None` means the encoder produced no access unit.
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
        let FrameData::I420 { strides, planes } = &frame.data else {
            return Err(invalid("H.264 input must be I420"));
        };
        let (width, height) = (frame.width as usize, frame.height as usize);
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
        #[cfg(windows)]
        let mut nvenc_failed = false;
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
                        width: frame.width,
                        height: frame.height,
                        screen: frame.screen,
                        pts_us: frame.pts_us,
                        seq: frame.seq,
                    }));
                }
                Err(error) => { eprintln!("[nvenc] encode failed: {error}"); nvenc_failed = true; }
            }
        }
        // A hardware encode failure at runtime drops to OpenH264 for the
        // rest of the session instead of tearing the stream down.
        #[cfg(windows)]
        if nvenc_failed {
            self.backend = Backend::Software(open_software(self.bitrate_bps, self.fps)?);
            self.hardware = false;
            self.request_idr = true;
            return self.encode(frame);
        }
        let Backend::Software(software) = &mut self.backend else {
            return Err(Error::other("NVENC backend unavailable on this platform"));
        };
        if strides[1] != strides[2] {
            return Err(invalid("OpenH264 requires matching U and V strides"));
        }
        if self.request_idr && self.last_dimensions == Some(dimensions) {
            software.force_intra_frame();
        }
        let source = I420 {
            width,
            height,
            strides: *strides,
            planes,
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

struct I420<'a> {
    width: usize,
    height: usize,
    strides: [usize; 3],
    planes: &'a [Vec<u8>; 3],
}

impl YUVSource for I420<'_> {
    fn dimensions(&self) -> (usize, usize) {
        (self.width, self.height)
    }
    fn strides(&self) -> (usize, usize, usize) {
        self.strides.into()
    }
    fn y(&self) -> &[u8] {
        &self.planes[0]
    }
    fn u(&self) -> &[u8] {
        &self.planes[1]
    }
    fn v(&self) -> &[u8] {
        &self.planes[2]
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
}
