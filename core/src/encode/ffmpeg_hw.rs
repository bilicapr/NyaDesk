//! Universal Windows GPU hardware video encoder via FFmpeg (`h264_qsv`,
//! `h264_amf`, `h264_mf`, and their HEVC counterparts).
//!
//! Supports zero-copy D3D11 GPU surfaces (`AV_PIX_FMT_D3D11` via a GPU-resident
//! `CopySubresourceRegion` into an `AVHWFramesContext` texture pool) when the
//! capture pipeline supplies `FrameData::D3d11Nv12`, with automatic fallback to
//! CPU `AV_PIX_FMT_NV12`.

use std::ffi::{CStr, CString, c_int, c_void};
use std::ptr;
use std::time::{Duration, Instant};

use ffmpeg_sys_next as ffi;
use openh264::nal_units;
use windows::Win32::Graphics::Direct3D11::{ID3D11Device, ID3D11Texture2D};
use windows::core::Interface;

use crate::encode::h264::Codec;
use crate::frame::{ColorRange, ColorSpace, Frame, FrameData};

const AVERROR_EAGAIN: c_int = -11;

/// Minimum spacing between AMF/MF context rebuilds requested by ABR. AMF and
/// MF only read `bit_rate`/`rc_*` inside their init callback, so an in-place
/// write to an already-opened `AVCodecContext` never reaches the driver;
/// rebuilding is the only way to apply a bitrate change, and it costs a
/// ~200–400 ms encoder stall plus a forced IDR, hence the cooldown.
const BITRATE_REBUILD_COOLDOWN: Duration = Duration::from_secs(4);

/// Prefix of FFmpeg's `AVD3D11VADeviceContext` (`libavutil/hwcontext_d3d11va.h`).
/// Only the leading `device` pointer is populated before `av_hwdevice_ctx_init`,
/// letting FFmpeg query the context/video interfaces and locks cleanly.
#[repr(C)]
struct AvD3d11vaDeviceContext {
    device: *mut c_void,
}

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

    fn supports_d3d11_input(self) -> bool {
        matches!(self, Self::Amf | Self::Mf)
    }
}

pub struct EncodedUnit {
    pub annex_b: Vec<u8>,
    pub keyframe: bool,
    pub pts_us: u64,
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
    hw_device_ctx: *mut ffi::AVBufferRef,
    hw_frames_ctx: *mut ffi::AVBufferRef,
    d3d11_device_key: usize,
    d3d11_input_active: bool,
    d3d11_input_disabled: bool,
    dimensions: Option<(u32, u32)>,
    color_space: ColorSpace,
    color_range: ColorRange,
    request_idr: bool,
    cached_config: Vec<u8>,
    /// Bitrate the currently open context was created with (0 until the first
    /// successful open). AMF/MF never observe live field updates, so this is
    /// what `needs_bitrate_rebuild` compares the ABR target against.
    applied_bitrate_bps: u32,
    last_rebuild: Option<Instant>,
    readback_y: Vec<u8>,
    readback_uv: Vec<u8>,
}

unsafe impl Send for FfmpegHwEncoder {}

impl FfmpegHwEncoder {
    /// Creates an FFmpeg hardware encoder. If `initial_size` is provided, opens
    /// directly at that resolution once (eliminating the throwaway 640×360 probe
    /// double-open that adds 200–430 ms to session startup).
    pub fn new(
        bitrate_bps: u32,
        fps: u32,
        codec: Codec,
        preferred: Option<&str>,
    ) -> Result<Self, String> {
        Self::new_with_size(bitrate_bps, fps, codec, preferred, None)
    }

    pub fn new_with_size(
        bitrate_bps: u32,
        fps: u32,
        codec: Codec,
        preferred: Option<&str>,
        initial_size: Option<(u32, u32)>,
    ) -> Result<Self, String> {
        let all = match preferred {
            Some("qsv") => vec![HwBackendKind::Qsv],
            Some("amf") => vec![HwBackendKind::Amf],
            Some("mf") => vec![HwBackendKind::Mf],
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

        let mut enc = Self {
            codec,
            bitrate_bps,
            fps,
            candidates,
            active_kind: None,
            ctx: ptr::null_mut(),
            av_frame: ptr::null_mut(),
            packet: ptr::null_mut(),
            hw_device_ctx: ptr::null_mut(),
            hw_frames_ctx: ptr::null_mut(),
            d3d11_device_key: 0,
            d3d11_input_active: false,
            d3d11_input_disabled: false,
            dimensions: None,
            color_space: ColorSpace::Bt709,
            color_range: ColorRange::Limited,
            request_idr: true,
            cached_config: Vec::new(),
            applied_bitrate_bps: 0,
            last_rebuild: None,
            readback_y: Vec::new(),
            readback_uv: Vec::new(),
        };

        if let Some((w, h)) = initial_size {
            let cs = ColorSpace::for_dimensions(w, h);
            enc.open_for_size(w, h, cs, ColorRange::Limited, None)?;
        } else {
            let kind = enc.probe_available()?;
            enc.active_kind = Some(kind);
        }
        Ok(enc)
    }

    pub fn backend_name(&self) -> &'static str {
        self.active_kind.map(HwBackendKind::label).unwrap_or("HW")
    }

    pub fn force_intra_frame(&mut self) {
        self.request_idr = true;
    }

    /// Updates the target bitrate/FPS for subsequent frames.
    ///
    /// FPS changes always reopen the context. QSV re-reads the rate-control
    /// fields on every frame and resets its MFX encoder, so a live in-place
    /// update is enough for it. AMF and MF bake `bit_rate`/`rc_*` into driver
    /// attributes inside their init callback and never look at the context
    /// again at runtime, so for them this only records the target; the next
    /// `encode()` rebuilds the context via `needs_bitrate_rebuild`.
    pub fn reconfigure(&mut self, bitrate_bps: u32, fps: u32) {
        let fps_changed = self.fps != fps;
        self.bitrate_bps = bitrate_bps;
        self.fps = fps;
        if fps_changed {
            self.request_idr = true;
            self.close_session();
        } else if !self.ctx.is_null() {
            let kind = self.active_kind.unwrap_or(HwBackendKind::Amf);
            match kind {
                HwBackendKind::Qsv => unsafe {
                    apply_rate_control_fields(self.ctx, kind, bitrate_bps, fps);
                },
                HwBackendKind::Amf | HwBackendKind::Mf => {}
            }
        }
    }

    /// Bitrate the currently running encoder was actually opened with.
    /// AMF/MF lag `bitrate_bps` until the next rebuild.
    pub fn applied_bitrate_bps(&self) -> u32 {
        self.applied_bitrate_bps
    }

    /// True when AMF/MF need a fresh `AVCodecContext` to observe the latest
    /// target bitrate (>= 20% away from what the open context was built with,
    /// at most once per `BITRATE_REBUILD_COOLDOWN`). QSV applies in place and
    /// NVENC lives in `nvenc.rs`, so only AMF/MF qualify here.
    fn needs_bitrate_rebuild(&self) -> bool {
        if self.applied_bitrate_bps == 0
            || !matches!(
                self.active_kind,
                Some(HwBackendKind::Amf) | Some(HwBackendKind::Mf)
            )
        {
            return false;
        }
        let target = u64::from(self.bitrate_bps);
        let applied = u64::from(self.applied_bitrate_bps);
        if target.abs_diff(applied) * 100 < applied * 20 {
            return false;
        }
        self.last_rebuild
            .is_none_or(|at| at.elapsed() >= BITRATE_REBUILD_COOLDOWN)
    }

    pub fn encode(&mut self, frame: &Frame) -> Result<Option<EncodedUnit>, String> {
        let dims = (frame.width, frame.height);
        let d3d11_dev = match &frame.data {
            FrameData::D3d11Nv12 { surface } if !self.d3d11_input_disabled => {
                Some(&surface.device)
            }
            _ => None,
        };
        let dev_key = d3d11_dev.map_or(0, |d| d.as_raw() as usize);
        // AMF/MF cannot retune bitrate on a live context; tear the session
        // down here so the regular need_open path below rebuilds it.
        let rebuilding_bitrate = self.needs_bitrate_rebuild();
        if rebuilding_bitrate {
            self.close_session();
        }
        let need_open = self.ctx.is_null()
            || self.dimensions != Some(dims)
            || self.color_space != frame.color_space
            || self.color_range != frame.color_range
            || (d3d11_dev.is_some()
                && !self.d3d11_input_active
                && self
                    .active_kind
                    .is_none_or(HwBackendKind::supports_d3d11_input))
            || (self.d3d11_input_active && dev_key != self.d3d11_device_key);

        if need_open {
            let opened = self.open_for_size(
                frame.width,
                frame.height,
                frame.color_space,
                frame.color_range,
                d3d11_dev,
            );
            if let Err(error) = opened {
                if !rebuilding_bitrate || self.applied_bitrate_bps == 0 {
                    return Err(error);
                }
                // The rebuild only existed to land a new ABR bitrate. If the
                // backend refuses to open at it, go back to the last known-good
                // bitrate and retry once: `h264.rs` treats any returned error as
                // a permanent downgrade to software OpenH264, which must not be
                // triggered by an ordinary ABR step.
                let fallback = self.applied_bitrate_bps;
                eprintln!(
                    "[ffmpeg-hw] bitrate rebuild to {}kbps failed ({error}); retrying at previously applied {}kbps",
                    self.bitrate_bps / 1000,
                    fallback / 1000,
                );
                self.bitrate_bps = fallback;
                self.open_for_size(
                    frame.width,
                    frame.height,
                    frame.color_space,
                    frame.color_range,
                    d3d11_dev,
                )
                .map_err(|retry| {
                    format!(
                        "bitrate rebuild failed at target ({error}) and at fallback {}kbps ({retry})",
                        fallback / 1000
                    )
                })?;
            }
        }

        unsafe {
            if self.d3d11_input_active {
                let FrameData::D3d11Nv12 { surface } = &frame.data else {
                    // Frame switched from GPU to CPU; reopen in CPU NV12 mode.
                    self.open_for_size(
                        frame.width,
                        frame.height,
                        frame.color_space,
                        frame.color_range,
                        None,
                    )?;
                    return self.encode(frame);
                };
                ffi::av_frame_unref(self.av_frame);
                let rc = ffi::av_hwframe_get_buffer(self.hw_frames_ctx, self.av_frame, 0);
                if rc < 0 {
                    return Err(format!("av_hwframe_get_buffer failed: {}", ff_err(rc)));
                }
                let dst_tex_raw = (*self.av_frame).data[0] as *mut c_void;
                let dst_subres = (*self.av_frame).data[1] as usize as u32;
                if dst_tex_raw.is_null() {
                    return Err("FFmpeg D3D11 hwframe returned null texture".to_string());
                }
                // Borrow FFmpeg's D3D11 texture without transferring COM ownership.
                let dst_tex = std::mem::ManuallyDrop::new(ID3D11Texture2D::from_raw(dst_tex_raw));
                surface.context.CopySubresourceRegion(
                    &*dst_tex,
                    dst_subres,
                    0,
                    0,
                    0,
                    &surface.texture,
                    surface.subresource,
                    None,
                );
                surface.context.Flush();
            } else {
                let rc = ffi::av_frame_make_writable(self.av_frame);
                if rc < 0 {
                    return Err(format!("av_frame_make_writable failed: {}", ff_err(rc)));
                }
                match &frame.data {
                    FrameData::D3d11Nv12 { surface } => {
                        surface
                            .readback_nv12(
                                frame.width,
                                frame.height,
                                &mut self.readback_y,
                                &mut self.readback_uv,
                            )
                            .map_err(|e| format!("D3D11 readback failed: {e}"))?;
                        copy_raw_nv12_to_avframe(
                            frame.width as usize,
                            frame.height as usize,
                            frame.width as usize,
                            frame.width as usize,
                            &self.readback_y,
                            &self.readback_uv,
                            self.av_frame,
                        )?;
                    }
                    _ => copy_to_nv12_avframe(frame, self.av_frame)?,
                }
            }

            // Preserve real capture PTS (microseconds) through the encoder so
            // delayed/primed packets retain their true timestamp.
            (*self.av_frame).pts = frame.pts_us as i64;
            if self.request_idr {
                (*self.av_frame).pict_type = ffi::AVPictureType::AV_PICTURE_TYPE_I;
                (*self.av_frame).flags |= ffi::AV_FRAME_FLAG_KEY as c_int;
            } else {
                (*self.av_frame).pict_type = ffi::AVPictureType::AV_PICTURE_TYPE_NONE;
                (*self.av_frame).flags &= !(ffi::AV_FRAME_FLAG_KEY as c_int);
            }

            let mut send_rc = ffi::avcodec_send_frame(self.ctx, self.av_frame);
            let mut latest = None;
            if send_rc == AVERROR_EAGAIN {
                // Drain queued packets first so async MFT/QSV encoders never
                // fail spuriously with EAGAIN.
                latest = self.drain_packets(frame.pts_us)?;
                send_rc = ffi::avcodec_send_frame(self.ctx, self.av_frame);
            }
            if send_rc < 0 {
                return Err(format!("avcodec_send_frame failed: {}", ff_err(send_rc)));
            }
            self.request_idr = false;

            if let Some(drained) = self.drain_packets(frame.pts_us)? {
                latest = Some(drained);
            }
            Ok(latest)
        }
    }

    /// Drains all currently ready packets from the encoder to prevent +1 frame
    /// latency buildup in async MFT/QSV pipelines, returning the newest unit.
    unsafe fn drain_packets(&mut self, fallback_pts_us: u64) -> Result<Option<EncodedUnit>, String> {
        let mut latest: Option<EncodedUnit> = None;
        loop {
            let recv_rc = unsafe { ffi::avcodec_receive_packet(self.ctx, self.packet) };
            if recv_rc == AVERROR_EAGAIN {
                break;
            }
            if recv_rc < 0 {
                return Err(format!(
                    "avcodec_receive_packet failed: {}",
                    ff_err(recv_rc)
                ));
            }
            let keyframe = unsafe { ((*self.packet).flags & ffi::AV_PKT_FLAG_KEY) != 0 };
            let pkt_pts = unsafe { (*self.packet).pts };
            let pts_us = if pkt_pts >= 0 {
                pkt_pts as u64
            } else {
                fallback_pts_us
            };
            let size = unsafe { (*self.packet).size.max(0) as usize };
            let mut annex_b = if size > 0 && unsafe { !(*self.packet).data.is_null() } {
                let mut v = Vec::with_capacity(size);
                unsafe {
                    ptr::copy_nonoverlapping((*self.packet).data, v.as_mut_ptr(), size);
                    v.set_len(size);
                }
                v
            } else {
                Vec::new()
            };
            unsafe { ffi::av_packet_unref(self.packet) };

            if annex_b.is_empty() {
                continue;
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
            // If an earlier drained packet was an IDR and a later P-frame also
            // arrived, prefer keeping the newest while preserving keyframe flag
            // only if it actually is a keyframe (note: in 1-in/1-out steady state
            // this loop runs once).
            latest = Some(EncodedUnit {
                annex_b,
                keyframe,
                pts_us,
            });
        }
        Ok(latest)
    }

    fn probe_available(&self) -> Result<HwBackendKind, String> {
        let mut errors = Vec::new();
        for &kind in &self.candidates {
            match try_open_context(
                kind,
                self.codec,
                640,
                360,
                self.bitrate_bps,
                self.fps,
                ColorSpace::Bt601,
                ColorRange::Limited,
                None,
            ) {
                Ok((mut ctx, mut hw_dev, mut hw_frames)) => {
                    unsafe {
                        ffi::avcodec_free_context(&mut ctx);
                        if !hw_frames.is_null() {
                            ffi::av_buffer_unref(&mut hw_frames);
                        }
                        if !hw_dev.is_null() {
                            ffi::av_buffer_unref(&mut hw_dev);
                        }
                    }
                    return Ok(kind);
                }
                Err(err) => {
                    errors.push(format!("{}={err}", kind.encoder_name(self.codec)));
                }
            }
        }
        Err(format!(
            "all FFmpeg hardware encoders failed: {}",
            errors.join("; ")
        ))
    }

    fn open_for_size(
        &mut self,
        width: u32,
        height: u32,
        color_space: ColorSpace,
        color_range: ColorRange,
        d3d11_device: Option<&ID3D11Device>,
    ) -> Result<(), String> {
        self.close_session();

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
            // Try zero-copy D3D11 first when supported by the backend and supplied by capture.
            let try_d3d11 =
                d3d11_device.filter(|_| !self.d3d11_input_disabled && kind.supports_d3d11_input());
            let opened = if let Some(dev) = try_d3d11 {
                match try_open_context(
                    kind,
                    self.codec,
                    width,
                    height,
                    self.bitrate_bps,
                    self.fps,
                    color_space,
                    color_range,
                    Some(dev),
                ) {
                    Ok(res) => Ok((res, true)),
                    Err(d3d_err) => {
                        eprintln!(
                            "[ffmpeg-hw] {} D3D11 zero-copy open failed ({d3d_err}); falling back to NV12",
                            kind.encoder_name(self.codec)
                        );
                        self.d3d11_input_disabled = true;
                        try_open_context(
                            kind,
                            self.codec,
                            width,
                            height,
                            self.bitrate_bps,
                            self.fps,
                            color_space,
                            color_range,
                            None,
                        )
                        .map(|res| (res, false))
                    }
                }
            } else {
                try_open_context(
                    kind,
                    self.codec,
                    width,
                    height,
                    self.bitrate_bps,
                    self.fps,
                    color_space,
                    color_range,
                    None,
                )
                .map(|res| (res, false))
            };

            match opened {
                Ok(((ctx, hw_dev, hw_frames), is_d3d11)) => {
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
                            let mut hf = hw_frames;
                            if !hf.is_null() {
                                ffi::av_buffer_unref(&mut hf);
                            }
                            let mut hd = hw_dev;
                            if !hd.is_null() {
                                ffi::av_buffer_unref(&mut hd);
                            }
                        }
                        return Err("failed to allocate AVFrame/AVPacket".to_string());
                    }
                    unsafe {
                        if !is_d3d11 {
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
                                return Err(format!(
                                    "av_frame_get_buffer failed: {}",
                                    ff_err(buf_rc)
                                ));
                            }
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
                    self.hw_device_ctx = hw_dev;
                    self.hw_frames_ctx = hw_frames;
                    self.d3d11_input_active = is_d3d11;
                    self.d3d11_device_key = if is_d3d11 {
                        d3d11_device.map_or(0, |d| d.as_raw() as usize)
                    } else {
                        0
                    };
                    self.dimensions = Some((width, height));
                    self.color_space = color_space;
                    self.color_range = color_range;
                    self.request_idr = true;
                    eprintln!(
                        "[ffmpeg-hw] opened {} ({}x{} @ {}fps, {}kbps, zero_copy_d3d11={}, {:?})",
                        kind.encoder_name(self.codec),
                        width,
                        height,
                        self.fps,
                        self.bitrate_bps / 1000,
                        is_d3d11,
                        color_space,
                    );
                    self.applied_bitrate_bps = self.bitrate_bps;
                    self.last_rebuild = Some(Instant::now());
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
            if !self.hw_frames_ctx.is_null() {
                ffi::av_buffer_unref(&mut self.hw_frames_ctx);
            }
            if !self.hw_device_ctx.is_null() {
                ffi::av_buffer_unref(&mut self.hw_device_ctx);
            }
        }
        self.d3d11_input_active = false;
        self.d3d11_device_key = 0;
        self.dimensions = None;
        self.cached_config.clear();
    }
}

impl Drop for FfmpegHwEncoder {
    fn drop(&mut self) {
        self.close_session();
    }
}

unsafe fn apply_rate_control_fields(
    ctx: *mut ffi::AVCodecContext,
    kind: HwBackendKind,
    bitrate_bps: u32,
    fps: u32,
) {
    let bps = i64::from(bitrate_bps);
    let frame_bits = (bps / i64::from(fps.max(1))).max(bps / 60);
    unsafe {
        (*ctx).bit_rate = bps;
        match kind {
            HwBackendKind::Mf => {
                // MediaFoundation MFT overshoots CBR severely (~2.4x) when
                // rc_max_rate and rc_buffer_size are loose; keep both tight.
                (*ctx).rc_max_rate = bps;
                (*ctx).rc_buffer_size = frame_bits
                    .saturating_mul(2)
                    .clamp(131_072, (bps / 4).max(131_072))
                    as c_int;
            }
            HwBackendKind::Amf | HwBackendKind::Qsv => {
                // Tight 3-frame VBV (matching NVENC) bounds keyframe/burst spikes.
                (*ctx).rc_max_rate = bps.saturating_add(bps / 8);
                (*ctx).rc_buffer_size = frame_bits
                    .saturating_mul(3)
                    .clamp(131_072, (bps / 2).max(131_072))
                    as c_int;
            }
        }
    }
}

unsafe fn create_d3d11_hw_contexts(
    device: &ID3D11Device,
    width: u32,
    height: u32,
) -> Result<(*mut ffi::AVBufferRef, *mut ffi::AVBufferRef), String> {
    unsafe {
        let mut hw_dev = ffi::av_hwdevice_ctx_alloc(ffi::AVHWDeviceType::AV_HWDEVICE_TYPE_D3D11VA);
        if hw_dev.is_null() {
            return Err("av_hwdevice_ctx_alloc(D3D11VA) failed".to_string());
        }
        let dev_ctx = (*hw_dev).data as *mut ffi::AVHWDeviceContext;
        let d3d11_hwctx = (*dev_ctx).hwctx as *mut AvD3d11vaDeviceContext;
        // Transfer one owned COM reference to FFmpeg (released in d3d11va_device_uninit).
        (*d3d11_hwctx).device = device.clone().into_raw();
        let init_rc = ffi::av_hwdevice_ctx_init(hw_dev);
        if init_rc < 0 {
            ffi::av_buffer_unref(&mut hw_dev);
            return Err(format!("av_hwdevice_ctx_init failed: {}", ff_err(init_rc)));
        }

        let mut hw_frames = ffi::av_hwframe_ctx_alloc(hw_dev);
        if hw_frames.is_null() {
            ffi::av_buffer_unref(&mut hw_dev);
            return Err("av_hwframe_ctx_alloc failed".to_string());
        }
        let frames_ctx = (*hw_frames).data as *mut ffi::AVHWFramesContext;
        (*frames_ctx).format = ffi::AVPixelFormat::AV_PIX_FMT_D3D11;
        (*frames_ctx).sw_format = ffi::AVPixelFormat::AV_PIX_FMT_NV12;
        (*frames_ctx).width = width as c_int;
        (*frames_ctx).height = height as c_int;
        // FFmpeg n9.x treats initial_pool_size as the ArraySize of a single
        // texture array. AMD drivers reject an NV12/P010 array with
        // ArraySize >= 3 unless D3D11_BIND_DECODER is set on the frames
        // context, which we never set, so av_hwframe_ctx_init failed with
        // E_INVALIDARG (0x80070057) and zero-copy was disabled for good.
        // 0 selects the dynamic pool, which allocates one single-slice
        // texture per frame and initialises fine on every driver tested.
        (*frames_ctx).initial_pool_size = 0;

        let finit_rc = ffi::av_hwframe_ctx_init(hw_frames);
        if finit_rc < 0 {
            ffi::av_buffer_unref(&mut hw_frames);
            ffi::av_buffer_unref(&mut hw_dev);
            return Err(format!("av_hwframe_ctx_init failed: {}", ff_err(finit_rc)));
        }
        Ok((hw_dev, hw_frames))
    }
}

#[allow(clippy::too_many_arguments)]
fn try_open_context(
    kind: HwBackendKind,
    codec: Codec,
    width: u32,
    height: u32,
    bitrate_bps: u32,
    fps: u32,
    color_space: ColorSpace,
    color_range: ColorRange,
    d3d11_device: Option<&ID3D11Device>,
) -> Result<
    (
        *mut ffi::AVCodecContext,
        *mut ffi::AVBufferRef,
        *mut ffi::AVBufferRef,
    ),
    String,
> {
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

        let mut hw_dev: *mut ffi::AVBufferRef = ptr::null_mut();
        let mut hw_frames: *mut ffi::AVBufferRef = ptr::null_mut();
        if let Some(dev) = d3d11_device {
            match create_d3d11_hw_contexts(dev, width, height) {
                Ok((hd, hf)) => {
                    hw_dev = hd;
                    hw_frames = hf;
                    (*ctx).pix_fmt = ffi::AVPixelFormat::AV_PIX_FMT_D3D11;
                    (*ctx).hw_device_ctx = ffi::av_buffer_ref(hw_dev);
                    (*ctx).hw_frames_ctx = ffi::av_buffer_ref(hw_frames);
                }
                Err(err) => {
                    ffi::avcodec_free_context(&mut ctx);
                    return Err(err);
                }
            }
        } else {
            (*ctx).pix_fmt = ffi::AVPixelFormat::AV_PIX_FMT_NV12;
        }

        (*ctx).width = width as c_int;
        (*ctx).height = height as c_int;
        // Microsecond time_base preserves real capture timestamps in AVPacket.pts.
        (*ctx).time_base = ffi::AVRational {
            num: 1,
            den: 1_000_000,
        };
        (*ctx).framerate = ffi::AVRational {
            num: fps.max(1) as c_int,
            den: 1,
        };
        apply_rate_control_fields(ctx, kind, bitrate_bps, fps);
        (*ctx).gop_size = (fps.saturating_mul(60)).clamp(60, 14_400) as c_int;
        (*ctx).max_b_frames = 0;
        (*ctx).flags |= ffi::AV_CODEC_FLAG_LOW_DELAY as c_int;
        (*ctx).colorspace = match color_space {
            ColorSpace::Bt709 => ffi::AVColorSpace::AVCOL_SPC_BT709,
            ColorSpace::Bt601 => ffi::AVColorSpace::AVCOL_SPC_SMPTE170M,
        };
        (*ctx).color_range = match color_range {
            ColorRange::Full => ffi::AVColorRange::AVCOL_RANGE_JPEG,
            ColorRange::Limited => ffi::AVColorRange::AVCOL_RANGE_MPEG,
        };

        let label = kind.encoder_name(codec);
        match kind {
            HwBackendKind::Qsv => {
                set_priv_opt(ctx, label, "preset", "veryfast");
                set_priv_opt(ctx, label, "async_depth", "1");
                set_priv_opt(ctx, label, "scenario", "displayremoting");
                set_priv_opt(ctx, label, "forced_idr", "1");
                set_priv_opt(ctx, label, "low_delay_brc", "1");
            }
            HwBackendKind::Amf => {
                set_priv_opt(ctx, label, "usage", "ultralowlatency");
                set_priv_opt(ctx, label, "quality", "speed");
                set_priv_opt(ctx, label, "latency", "1");
                set_priv_opt(ctx, label, "async_depth", "1");
                set_priv_opt(ctx, label, "forced_idr", "1");
                set_priv_opt(ctx, label, "rc", "cbr");
                set_priv_opt(ctx, label, "enforce_hrd", "1");
                set_priv_opt(ctx, label, "preanalysis", "0");
                set_priv_opt(ctx, label, "preencode", "0");
                set_priv_opt(ctx, label, "filler_data", "0");
                set_priv_opt(ctx, label, "vbaq", "0");
                match codec {
                    Codec::H264 => {
                        set_priv_opt(ctx, label, "max_b_frames", "0");
                        set_priv_opt(ctx, label, "bf", "0");
                        set_priv_opt(ctx, label, "frame_skipping", "0");
                        set_priv_opt(ctx, label, "header_spacing", "0");
                    }
                    Codec::Hevc => {
                        set_priv_opt(ctx, label, "header_insertion_mode", "idr");
                        set_priv_opt(ctx, label, "skip_frame", "0");
                    }
                }
            }
            HwBackendKind::Mf => {
                set_priv_opt(ctx, label, "hw_encoding", "1");
                set_priv_opt(ctx, label, "scenario", "display_remoting");
                set_priv_opt(ctx, label, "rate_control", "cbr");
            }
        }

        let rc = ffi::avcodec_open2(ctx, av_codec, ptr::null_mut());
        if rc < 0 {
            let msg = ff_err(rc);
            ffi::avcodec_free_context(&mut ctx);
            if !hw_frames.is_null() {
                ffi::av_buffer_unref(&mut hw_frames);
            }
            if !hw_dev.is_null() {
                ffi::av_buffer_unref(&mut hw_dev);
            }
            return Err(format!("avcodec_open2 failed: {msg}"));
        }
        Ok((ctx, hw_dev, hw_frames))
    }
}

unsafe fn set_priv_opt(ctx: *mut ffi::AVCodecContext, enc_label: &str, key: &str, val: &str) {
    let k = CString::new(key).unwrap();
    let v = CString::new(val).unwrap();
    let rc = unsafe { ffi::av_opt_set((*ctx).priv_data, k.as_ptr(), v.as_ptr(), 0) };
    if rc < 0 {
        eprintln!(
            "[ffmpeg-hw] {enc_label} option {key}={val} rejected: {}",
            ff_err(rc)
        );
    }
}

unsafe fn copy_raw_nv12_to_avframe(
    w: usize,
    h: usize,
    y_stride: usize,
    uv_stride: usize,
    y: &[u8],
    uv: &[u8],
    dst: *mut ffi::AVFrame,
) -> Result<(), String> {
    let dst_y_stride = unsafe { (*dst).linesize[0] as usize };
    let dst_uv_stride = unsafe { (*dst).linesize[1] as usize };
    let dst_y = unsafe { (*dst).data[0] };
    let dst_uv = unsafe { (*dst).data[1] };
    if dst_y.is_null() || dst_uv.is_null() || dst_y_stride < w || dst_uv_stride < w {
        return Err("invalid AVFrame NV12 planes".to_string());
    }
    unsafe {
        if y_stride == dst_y_stride && dst_y_stride == w {
            ptr::copy_nonoverlapping(y.as_ptr(), dst_y, w * h);
        } else {
            for row in 0..h {
                ptr::copy_nonoverlapping(
                    y.as_ptr().add(row * y_stride),
                    dst_y.add(row * dst_y_stride),
                    w,
                );
            }
        }
        if uv_stride == dst_uv_stride && dst_uv_stride == w {
            ptr::copy_nonoverlapping(uv.as_ptr(), dst_uv, w * (h / 2));
        } else {
            for row in 0..(h / 2) {
                ptr::copy_nonoverlapping(
                    uv.as_ptr().add(row * uv_stride),
                    dst_uv.add(row * dst_uv_stride),
                    w,
                );
            }
        }
    }
    Ok(())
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
        } => unsafe { copy_raw_nv12_to_avframe(w, h, *y_stride, *uv_stride, y, uv, dst) },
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
