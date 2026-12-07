//! Universal Windows GPU hardware video encoder via FFmpeg (`h264_qsv`,
//! `h264_amf`, `h264_mf`, and their HEVC counterparts).
//!
//! Covers Intel Quick Sync Video (iGPU / Arc), AMD AMF (Radeon / Ryzen iGPU),
//! and Windows Media Foundation Hardware MFT (universal fallback across Intel,
//! AMD, NVIDIA, and Qualcomm GPUs) using the FFmpeg runtime already shipped
//! with NyaDesk. Takes NV12 frames directly from the D3D11 VideoProcessor path.

use std::ffi::{CStr, CString, c_int};
use std::ptr;

use ffmpeg_sys_next as ffi;
use openh264::nal_units;

use crate::encode::h264::Codec;
use crate::frame::{Frame, FrameData};

const AVERROR_EAGAIN: c_int = -11;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum HwBackendKind {
    Qsv,
    Amf,
    Mf,
}

impl HwBackendKind {
    fn encoder_name(self, codec: Codec) -> &'static str {
        match (self, codec) {
            (Self::Qsv, Codec::H264) => "h264_qsv",
            (Self::Qsv, Codec::Hevc) => "hevc_qsv",
            (Self::Amf, Codec::H264) => "h264_amf",
            (Self::Amf, Codec::Hevc) => "hevc_amf",
            (Self::Mf, Codec::H264) => "h264_mf",
            (Self::Mf, Codec::Hevc) => "hevc_mf",
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::Qsv => "QSV",
            Self::Amf => "AMF",
            Self::Mf => "MF",
        }
    }
}

pub struct EncodedUnit {
    pub annex_b: Vec<u8>,
    pub keyframe: bool,
}

pub struct FfmpegHwEncoder {
    codec: Codec,
    bitrate_bps: u32,
    fps: u32,
    candidates: Vec<HwBackendKind>,
    active_kind: Option<HwBackendKind>,
    ctx: *mut ffi::AVCodecContext,
    av_frame: *mut ffi::AVFrame,
    packet: *mut ffi::AVPacket,
    dimensions: Option<(u32, u32)>,
    frame_index: i64,
    request_idr: bool,
    cached_config: Vec<u8>,
}

unsafe impl Send for FfmpegHwEncoder {}

impl FfmpegHwEncoder {
    /// Creates a lazy FFmpeg hardware encoder. If `preferred` is `Some("qsv"|"amf"|"mf")`,
    /// only that backend is attempted; otherwise QSV -> AMF -> MF are tried in order.
    pub fn new(bitrate_bps: u32, fps: u32, codec: Codec, preferred: Option<&str>) -> Result<Self, String> {
        let all = match preferred {
            Some("qsv") => vec![HwBackendKind::Qsv],
            Some("amf") => vec![HwBackendKind::Amf],
            Some("mf") => vec![HwBackendKind::Mf],
            // Prefer zero-delay hardware encoders (QSV async_depth=1, AMD AMF
            // ultralowlatency) before MediaFoundation MFT (which may buffer
            // 1-2 frames in its async queue).
            _ => vec![HwBackendKind::Qsv, HwBackendKind::Amf, HwBackendKind::Mf],
        };

        let mut candidates = Vec::new();
        for kind in all {
            let name = CString::new(kind.encoder_name(codec)).unwrap();
            let found = unsafe { ffi::avcodec_find_encoder_by_name(name.as_ptr()) };
            if !found.is_null() {
                candidates.push(kind);
            }
        }
        if candidates.is_empty() {
            return Err("no FFmpeg hardware encoder compiled in".to_string());
        }

        // Verify at least one candidate can open on this machine's GPU so
        // callers immediately know whether hardware encoding is available.
        let mut enc = Self {
            codec,
            bitrate_bps,
            fps,
            candidates,
            active_kind: None,
            ctx: ptr::null_mut(),
            av_frame: ptr::null_mut(),
            packet: ptr::null_mut(),
            dimensions: None,
            frame_index: 0,
            request_idr: true,
            cached_config: Vec::new(),
        };
        let kind = enc.probe_available()?;
        enc.active_kind = Some(kind);
        Ok(enc)
    }

    pub fn backend_name(&self) -> &'static str {
        self.active_kind.map(HwBackendKind::label).unwrap_or("HW")
    }

    pub fn force_intra_frame(&mut self) {
        self.request_idr = true;
    }

    pub fn reconfigure(&mut self, bitrate_bps: u32, fps: u32) {
        self.bitrate_bps = bitrate_bps;
        self.fps = fps;
        self.request_idr = true;
        // Reopen cleanly on next frame with updated rate control & GOP.
        self.close_session();
    }

    pub fn encode(&mut self, frame: &Frame) -> Result<Option<EncodedUnit>, String> {
        let dims = (frame.width, frame.height);
        if self.ctx.is_null() || self.dimensions != Some(dims) {
            self.open_for_size(frame.width, frame.height)?;
        }

        unsafe {
            let rc = ffi::av_frame_make_writable(self.av_frame);
            if rc < 0 {
                return Err(format!("av_frame_make_writable failed: {}", ff_err(rc)));
            }
            copy_to_nv12_avframe(frame, self.av_frame)?;
            (*self.av_frame).pts = self.frame_index;
            self.frame_index += 1;
            if self.request_idr {
                (*self.av_frame).pict_type = ffi::AVPictureType::AV_PICTURE_TYPE_I;
                (*self.av_frame).flags |= ffi::AV_FRAME_FLAG_KEY as c_int;
            } else {
                (*self.av_frame).pict_type = ffi::AVPictureType::AV_PICTURE_TYPE_NONE;
                (*self.av_frame).flags &= !(ffi::AV_FRAME_FLAG_KEY as c_int);
            }

            let send_rc = ffi::avcodec_send_frame(self.ctx, self.av_frame);
            if send_rc < 0 {
                return Err(format!("avcodec_send_frame failed: {}", ff_err(send_rc)));
            }
            // Clear immediately after queuing so MFT 1-2 frame priming does not
            // mark consecutive frames as back-to-back IDRs.
            self.request_idr = false;

            let recv_rc = ffi::avcodec_receive_packet(self.ctx, self.packet);
            if recv_rc == AVERROR_EAGAIN {
                return Ok(None);
            }
            if recv_rc < 0 {
                return Err(format!("avcodec_receive_packet failed: {}", ff_err(recv_rc)));
            }

            let keyframe = ((*self.packet).flags & ffi::AV_PKT_FLAG_KEY) != 0;
            let size = (*self.packet).size.max(0) as usize;
            let mut annex_b = if size > 0 && !(*self.packet).data.is_null() {
                std::slice::from_raw_parts((*self.packet).data, size).to_vec()
            } else {
                Vec::new()
            };
            ffi::av_packet_unref(self.packet);

            if annex_b.is_empty() {
                return Ok(None);
            }

            let config = extract_config_nals(self.codec, &annex_b);
            if !config.is_empty() {
                self.cached_config = config;
            } else if keyframe && !self.cached_config.is_empty() {
                let mut combined = Vec::with_capacity(self.cached_config.len() + annex_b.len());
                combined.extend_from_slice(&self.cached_config);
                combined.extend_from_slice(&annex_b);
                annex_b = combined;
            }

            Ok(Some(EncodedUnit { annex_b, keyframe }))
        }
    }

    fn probe_available(&self) -> Result<HwBackendKind, String> {
        let mut errors = Vec::new();
        for &kind in &self.candidates {
            match try_open_context(kind, self.codec, 640, 360, self.bitrate_bps, self.fps) {
                Ok(mut ctx) => {
                    unsafe { ffi::avcodec_free_context(&mut ctx) };
                    return Ok(kind);
                }
                Err(err) => {
                    errors.push(format!("{}={err}", kind.encoder_name(self.codec)));
                }
            }
        }
        Err(format!("all FFmpeg hardware encoders failed: {}", errors.join("; ")))
    }

    fn open_for_size(&mut self, width: u32, height: u32) -> Result<(), String> {
        self.close_session();

        // Try the previously probed/working candidate first, then any remaining candidates.
        let mut order = Vec::with_capacity(self.candidates.len());
        if let Some(active) = self.active_kind {
            order.push(active);
        }
        for &k in &self.candidates {
            if !order.contains(&k) {
                order.push(k);
            }
        }

        let mut errors = Vec::new();
        for kind in order {
            match try_open_context(kind, self.codec, width, height, self.bitrate_bps, self.fps) {
                Ok(ctx) => {
                    let av_frame = unsafe { ffi::av_frame_alloc() };
                    let packet = unsafe { ffi::av_packet_alloc() };
                    if av_frame.is_null() || packet.is_null() {
                        unsafe {
                            if !av_frame.is_null() {
                                let mut f = av_frame;
                                ffi::av_frame_free(&mut f);
                            }
                            if !packet.is_null() {
                                let mut p = packet;
                                ffi::av_packet_free(&mut p);
                            }
                            let mut c = ctx;
                            ffi::avcodec_free_context(&mut c);
                        }
                        return Err("failed to allocate AVFrame/AVPacket".to_string());
                    }
                    unsafe {
                        (*av_frame).format = ffi::AVPixelFormat::AV_PIX_FMT_NV12 as c_int;
                        (*av_frame).width = width as c_int;
                        (*av_frame).height = height as c_int;
                        let buf_rc = ffi::av_frame_get_buffer(av_frame, 32);
                        if buf_rc < 0 {
                            let mut f = av_frame;
                            let mut p = packet;
                            let mut c = ctx;
                            ffi::av_frame_free(&mut f);
                            ffi::av_packet_free(&mut p);
                            ffi::avcodec_free_context(&mut c);
                            return Err(format!("av_frame_get_buffer failed: {}", ff_err(buf_rc)));
                        }
                        if !(*ctx).extradata.is_null() && (*ctx).extradata_size > 4 {
                            let extra = std::slice::from_raw_parts(
                                (*ctx).extradata,
                                (*ctx).extradata_size as usize,
                            );
                            let cfg = extract_config_nals(self.codec, extra);
                            if !cfg.is_empty() {
                                self.cached_config = cfg;
                            }
                        }
                    }
                    self.active_kind = Some(kind);
                    self.ctx = ctx;
                    self.av_frame = av_frame;
                    self.packet = packet;
                    self.dimensions = Some((width, height));
                    self.frame_index = 0;
                    self.request_idr = true;
                    eprintln!(
                        "[ffmpeg-hw] opened {} ({}x{} @ {}fps, {}kbps)",
                        kind.encoder_name(self.codec),
                        width,
                        height,
                        self.fps,
                        self.bitrate_bps / 1000
                    );
                    return Ok(());
                }
                Err(err) => {
                    errors.push(format!("{}={err}", kind.encoder_name(self.codec)));
                }
            }
        }
        Err(format!(
            "failed to open FFmpeg HW encoder for {width}x{height}: {}",
            errors.join("; ")
        ))
    }

    fn close_session(&mut self) {
        unsafe {
            if !self.packet.is_null() {
                ffi::av_packet_free(&mut self.packet);
            }
            if !self.av_frame.is_null() {
                ffi::av_frame_free(&mut self.av_frame);
            }
            if !self.ctx.is_null() {
                ffi::avcodec_free_context(&mut self.ctx);
            }
        }
        self.dimensions = None;
        self.cached_config.clear();
    }
}

impl Drop for FfmpegHwEncoder {
    fn drop(&mut self) {
        self.close_session();
    }
}

fn try_open_context(
    kind: HwBackendKind,
    codec: Codec,
    width: u32,
    height: u32,
    bitrate_bps: u32,
    fps: u32,
) -> Result<*mut ffi::AVCodecContext, String> {
    let enc_name = CString::new(kind.encoder_name(codec)).unwrap();
    unsafe {
        let av_codec = ffi::avcodec_find_encoder_by_name(enc_name.as_ptr());
        if av_codec.is_null() {
            return Err("encoder not found".to_string());
        }
        let mut ctx = ffi::avcodec_alloc_context3(av_codec);
        if ctx.is_null() {
            return Err("avcodec_alloc_context3 failed".to_string());
        }

        (*ctx).width = width as c_int;
        (*ctx).height = height as c_int;
        (*ctx).pix_fmt = ffi::AVPixelFormat::AV_PIX_FMT_NV12;
        (*ctx).time_base = ffi::AVRational {
            num: 1,
            den: fps.max(1) as c_int,
        };
        (*ctx).framerate = ffi::AVRational {
            num: fps.max(1) as c_int,
            den: 1,
        };
        (*ctx).bit_rate = bitrate_bps as i64;
        (*ctx).rc_max_rate = (bitrate_bps as i64).saturating_mul(3) / 2;
        (*ctx).rc_buffer_size = (bitrate_bps as i64).clamp(500_000, i32::MAX as i64) as c_int;
        (*ctx).gop_size = (fps.saturating_mul(60)).clamp(60, 14_400) as c_int;
        (*ctx).max_b_frames = 0;
        (*ctx).flags |= ffi::AV_CODEC_FLAG_LOW_DELAY as c_int;
        (*ctx).colorspace = ffi::AVColorSpace::AVCOL_SPC_SMPTE170M;
        (*ctx).color_range = ffi::AVColorRange::AVCOL_RANGE_MPEG;

        match kind {
            HwBackendKind::Qsv => {
                set_priv_opt(ctx, "preset", "veryfast");
                set_priv_opt(ctx, "async_depth", "1");
                set_priv_opt(ctx, "scenario", "displayremoting");
                set_priv_opt(ctx, "forced_idr", "1");
                set_priv_opt(ctx, "low_delay_brc", "1");
            }
            HwBackendKind::Amf => {
                set_priv_opt(ctx, "usage", "ultralowlatency");
                set_priv_opt(ctx, "quality", "speed");
                set_priv_opt(ctx, "latency", "1");
                set_priv_opt(ctx, "header_insertion_mode", "idr");
                set_priv_opt(ctx, "async_depth", "1");
                set_priv_opt(ctx, "forced_idr", "1");
                set_priv_opt(ctx, "max_b_frames", "0");
                set_priv_opt(ctx, "bf", "0");
                set_priv_opt(ctx, "rc", "cbr");
            }
            HwBackendKind::Mf => {
                set_priv_opt(ctx, "hw_encoding", "1");
                set_priv_opt(ctx, "scenario", "display_remoting");
                set_priv_opt(ctx, "rate_control", "cbr");
            }
        }

        let rc = ffi::avcodec_open2(ctx, av_codec, ptr::null_mut());
        if rc < 0 {
            let msg = ff_err(rc);
            ffi::avcodec_free_context(&mut ctx);
            return Err(format!("avcodec_open2 failed: {msg}"));
        }
        Ok(ctx)
    }
}

unsafe fn set_priv_opt(ctx: *mut ffi::AVCodecContext, key: &str, val: &str) {
    let k = CString::new(key).unwrap();
    let v = CString::new(val).unwrap();
    unsafe {
        let _ = ffi::av_opt_set((*ctx).priv_data, k.as_ptr(), v.as_ptr(), 0);
    }
}

unsafe fn copy_to_nv12_avframe(frame: &Frame, dst: *mut ffi::AVFrame) -> Result<(), String> {
    let w = frame.width as usize;
    let h = frame.height as usize;
    let dst_y_stride = unsafe { (*dst).linesize[0] as usize };
    let dst_uv_stride = unsafe { (*dst).linesize[1] as usize };
    let dst_y = unsafe { (*dst).data[0] };
    let dst_uv = unsafe { (*dst).data[1] };
    if dst_y.is_null() || dst_uv.is_null() || dst_y_stride < w || dst_uv_stride < w {
        return Err("invalid AVFrame NV12 planes".to_string());
    }

    match &frame.data {
        FrameData::Nv12 {
            y_stride,
            uv_stride,
            y,
            uv,
        } => unsafe {
            for row in 0..h {
                ptr::copy_nonoverlapping(
                    y.as_ptr().add(row * *y_stride),
                    dst_y.add(row * dst_y_stride),
                    w,
                );
            }
            for row in 0..(h / 2) {
                ptr::copy_nonoverlapping(
                    uv.as_ptr().add(row * *uv_stride),
                    dst_uv.add(row * dst_uv_stride),
                    w,
                );
            }
            Ok(())
        },
        FrameData::I420 { strides, planes } => unsafe {
            for row in 0..h {
                ptr::copy_nonoverlapping(
                    planes[0].as_ptr().add(row * strides[0]),
                    dst_y.add(row * dst_y_stride),
                    w,
                );
            }
            let cw = w / 2;
            let ch = h / 2;
            for row in 0..ch {
                let u_row = &planes[1][row * strides[1]..row * strides[1] + cw];
                let v_row = &planes[2][row * strides[2]..row * strides[2] + cw];
                let out_row = std::slice::from_raw_parts_mut(dst_uv.add(row * dst_uv_stride), w);
                for x in 0..cw {
                    out_row[x * 2] = u_row[x];
                    out_row[x * 2 + 1] = v_row[x];
                }
            }
            Ok(())
        },
        _ => Err("FFmpeg HW encoder expects NV12 or I420 frame".to_string()),
    }
}

fn extract_config_nals(codec: Codec, annex_b: &[u8]) -> Vec<u8> {
    let mut out = Vec::new();
    for nal in nal_units(annex_b) {
        let header = if nal.starts_with(&[0, 0, 0, 1]) { 4 } else { 3 };
        let Some(&byte) = nal.get(header) else {
            continue;
        };
        let is_cfg = match codec {
            Codec::H264 => matches!(byte & 0x1f, 7 | 8),
            Codec::Hevc => matches!((byte >> 1) & 0x3f, 32 | 33 | 34),
        };
        if is_cfg {
            out.extend_from_slice(nal);
        }
    }
    out
}

fn ff_err(code: c_int) -> String {
    let mut buf = [0i8; 128];
    unsafe {
        ffi::av_strerror(code, buf.as_mut_ptr(), buf.len());
        CStr::from_ptr(buf.as_ptr()).to_string_lossy().into_owned()
    }
}
