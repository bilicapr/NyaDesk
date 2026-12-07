//! FFmpeg H.264 decoding with D3D11VA hardware acceleration (Windows).
//!
//! The decoder prefers the D3D11 hardware format reported by the decoder; if
//! hardware surfaces are unavailable the same FFmpeg decoder falls back to
//! software YUV420P output. Hardware frames are copied back to system memory
//! with av_hwframe_transfer_data and converted to RGBA.

use std::ffi::{c_char, c_int, c_void};
use std::ptr;

use ffmpeg_sys_next as ffi;

use crate::decode::h264::{DecodedFrame, DecodedYuvFrame, YuvFormat};

const AVERROR_EAGAIN: c_int = -11;
const AVERROR_EOF: c_int = -541_478_725;

pub struct FfmpegDecoder {
    ctx: *mut ffi::AVCodecContext,
    packet: *mut ffi::AVPacket,
    frame: *mut ffi::AVFrame,
    sw_frame: *mut ffi::AVFrame,
    hw_device: *mut ffi::AVBufferRef,
    hardware: bool,
    opened: bool,
    is_hevc: bool,
    timestamp: i64,
    sws: *mut ffi::SwsContext,
    sws_key: Option<(i32, i32, i32)>,
}

unsafe impl Send for FfmpegDecoder {}

unsafe extern "C" fn choose_format(
    _ctx: *mut ffi::AVCodecContext,
    list: *const ffi::AVPixelFormat,
) -> ffi::AVPixelFormat {
    if list.is_null() {
        return ffi::AVPixelFormat::AV_PIX_FMT_NONE;
    }
    let mut preferred = ffi::AVPixelFormat::AV_PIX_FMT_NONE;
    let mut fallback = ffi::AVPixelFormat::AV_PIX_FMT_NONE;
    let mut index = 0usize;
    loop {
        let format = unsafe { *list.add(index) };
        if format == ffi::AVPixelFormat::AV_PIX_FMT_NONE || index > 64 {
            break;
        }
        match format {
            ffi::AVPixelFormat::AV_PIX_FMT_D3D11 => {
                preferred = format;
                break;
            }
            ffi::AVPixelFormat::AV_PIX_FMT_NV12 | ffi::AVPixelFormat::AV_PIX_FMT_YUV420P
                if fallback == ffi::AVPixelFormat::AV_PIX_FMT_NONE =>
            {
                fallback = format;
            }
            _ => {}
        }
        if fallback == ffi::AVPixelFormat::AV_PIX_FMT_NONE {
            fallback = format;
        }
        index += 1;
    }
    if preferred != ffi::AVPixelFormat::AV_PIX_FMT_NONE {
        preferred
    } else {
        fallback
    }
}

impl FfmpegDecoder {
    pub fn new() -> Result<Self, String> {
        // The codec (H.264 or HEVC) is sniffed from the first access unit, so
        // the decoder opens lazily and the device manager is shared.
        Ok(Self {
            ctx: ptr::null_mut(),
            packet: ptr::null_mut(),
            frame: ptr::null_mut(),
            sw_frame: ptr::null_mut(),
            hw_device: ptr::null_mut(),
            hardware: false,
            opened: false,
            is_hevc: false,
            timestamp: 0,
            sws: ptr::null_mut(),
            sws_key: None,
        })
    }

    pub fn is_hevc(&self) -> bool {
        self.is_hevc
    }

    fn reset_codec(&mut self) {
        unsafe {
            if !self.sws.is_null() {
                ffi::sws_freeContext(self.sws);
                self.sws = ptr::null_mut();
                self.sws_key = None;
            }
            if !self.sw_frame.is_null() {
                ffi::av_frame_free(&mut self.sw_frame);
            }
            if !self.frame.is_null() {
                ffi::av_frame_free(&mut self.frame);
            }
            if !self.packet.is_null() {
                ffi::av_packet_free(&mut self.packet);
            }
            if !self.ctx.is_null() {
                ffi::avcodec_free_context(&mut self.ctx);
            }
            if !self.hw_device.is_null() {
                ffi::av_buffer_unref(&mut self.hw_device);
            }
        }
        self.opened = false;
        self.hardware = false;
    }

    fn open(&mut self, codec: ffi::AVCodecID) -> Result<(), String> {
        unsafe {
            let decoder = ffi::avcodec_find_decoder(codec);
            if decoder.is_null() {
                return Err(format!("ffmpeg has no decoder for {codec:?}"));
            }
            let ctx = ffi::avcodec_alloc_context3(decoder);
            if ctx.is_null() {
                return Err("avcodec_alloc_context3 failed".into());
            }

            // Low latency: no frame threading, emit each access unit at once.
            (*ctx).flags |= ffi::AV_CODEC_FLAG_LOW_DELAY as i32;
            (*ctx).flags2 |= ffi::AV_CODEC_FLAG2_FAST as i32;
            (*ctx).thread_type = 2; // FF_THREAD_SLICE
            let mut hw_device: *mut ffi::AVBufferRef = ptr::null_mut();
            let created = ffi::av_hwdevice_ctx_create(
                &mut hw_device,
                ffi::AVHWDeviceType::AV_HWDEVICE_TYPE_D3D11VA,
                ptr::null(),
                ptr::null_mut(),
                0,
            );
            if created >= 0 && !hw_device.is_null() {
                (*ctx).hw_device_ctx = ffi::av_buffer_ref(hw_device);
                (*ctx).get_format = Some(choose_format);
                self.hardware = true;
            } else {
                hw_device = ptr::null_mut();
            }

            let opened = ffi::avcodec_open2(ctx, decoder, ptr::null_mut());
            if opened < 0 {
                let mut ctx_slot = ctx;
                let _ = ffi::avcodec_free_context(&mut ctx_slot);
                if !hw_device.is_null() {
                    let mut slot = hw_device;
                    ffi::av_buffer_unref(&mut slot);
                }
                return Err(format!("avcodec_open2 failed: {opened}"));
            }
            let packet = ffi::av_packet_alloc();
            let frame = ffi::av_frame_alloc();
            let sw_frame = ffi::av_frame_alloc();
            if packet.is_null() || frame.is_null() || sw_frame.is_null() {
                return Err("ffmpeg frame allocation failed".into());
            }
            self.ctx = ctx;
            self.packet = packet;
            self.frame = frame;
            self.sw_frame = sw_frame;
            self.hw_device = hw_device;
            self.opened = true;
            self.is_hevc = codec == ffi::AVCodecID::AV_CODEC_ID_HEVC;
            Ok(())
        }
    }

    pub fn is_hardware(&self) -> bool {
        self.hardware
    }

    fn ensure_codec(&mut self, annex_b: &[u8]) -> Result<(), String> {
        let detected = detect_codec_from_params(annex_b);
        if self.opened {
            if let Some(want_hevc) = detected {
                if want_hevc != self.is_hevc {
                    self.reset_codec();
                }
            }
        }
        if !self.opened {
            let want_hevc = detected.unwrap_or_else(|| looks_like_hevc(annex_b));
            let codec = if want_hevc {
                ffi::AVCodecID::AV_CODEC_ID_HEVC
            } else {
                ffi::AVCodecID::AV_CODEC_ID_H264
            };
            self.open(codec)?;
        }
        Ok(())
    }

    /// Decodes an Annex-B packet directly into packed NV12 or I420 with ZERO
    /// CPU YUV->RGBA conversion (for GPU shader rendering).
    pub fn decode_yuv(&mut self, annex_b: &[u8]) -> Result<Option<DecodedYuvFrame>, String> {
        if annex_b.is_empty() || annex_b.len() > i32::MAX as usize {
            return Err("invalid Annex-B packet length".into());
        }
        self.ensure_codec(annex_b)?;
        unsafe {
            let size = annex_b.len() as c_int;
            if ffi::av_new_packet(self.packet, size) < 0 {
                return Err("av_new_packet failed".into());
            }
            ptr::copy_nonoverlapping(annex_b.as_ptr(), (*self.packet).data, annex_b.len());
            self.timestamp += 1;
            (*self.packet).pts = self.timestamp;
            (*self.packet).dts = self.timestamp;
            let sent = ffi::avcodec_send_packet(self.ctx, self.packet);
            ffi::av_packet_unref(self.packet);
            if sent < 0 && sent != AVERROR_EAGAIN {
                return Err(format!("avcodec_send_packet failed: {sent}"));
            }

            let mut latest: Option<DecodedYuvFrame> = None;
            loop {
                ffi::av_frame_unref(self.frame);
                let received = ffi::avcodec_receive_frame(self.ctx, self.frame);
                if received == AVERROR_EAGAIN || received == AVERROR_EOF {
                    break;
                }
                if received < 0 {
                    return Err(format!("avcodec_receive_frame failed: {received}"));
                }
                latest = Some(self.extract_yuv()?);
            }
            Ok(latest)
        }
    }

    unsafe fn extract_yuv(&mut self) -> Result<DecodedYuvFrame, String> {
        unsafe {
            let format = (*self.frame).format;
            let src_frame: &ffi::AVFrame =
                if format == ffi::AVPixelFormat::AV_PIX_FMT_D3D11 as c_int {
                    ffi::av_frame_unref(self.sw_frame);
                    let transferred = ffi::av_hwframe_transfer_data(self.sw_frame, self.frame, 0);
                    if transferred < 0 {
                        return Err(format!("av_hwframe_transfer_data failed: {transferred}"));
                    }
                    self.hardware = true;
                    &*self.sw_frame
                } else {
                    self.hardware = false;
                    &*self.frame
                };
            let width = src_frame.width.max(0) as usize;
            let height = src_frame.height.max(0) as usize;
            if width == 0 || height == 0 {
                return Err("decoded frame has no size".into());
            }
            let fmt = src_frame.format;
            if fmt == ffi::AVPixelFormat::AV_PIX_FMT_NV12 as c_int {
                let y_pitch = usize::try_from(src_frame.linesize[0]).unwrap_or(0);
                let uv_pitch = usize::try_from(src_frame.linesize[1]).unwrap_or(0);
                let y_src = src_frame.data[0];
                let uv_src = src_frame.data[1];
                if y_src.is_null() || uv_src.is_null() || y_pitch < width || uv_pitch < width {
                    return Err("invalid NV12 AVFrame planes".into());
                }
                let uv_h = height.div_ceil(2);
                let y_bytes = width
                    .checked_mul(height)
                    .ok_or_else(|| "NV12 Y plane size overflows".to_string())?;
                let uv_bytes = width
                    .checked_mul(uv_h)
                    .ok_or_else(|| "NV12 UV plane size overflows".to_string())?;
                let total = y_bytes
                    .checked_add(uv_bytes)
                    .ok_or_else(|| "NV12 buffer size overflows".to_string())?;
                let mut data = Vec::with_capacity(total);
                let dst_ptr = data.as_mut_ptr();
                if y_pitch == width {
                    ptr::copy_nonoverlapping(y_src, dst_ptr, y_bytes);
                } else {
                    for row in 0..height {
                        ptr::copy_nonoverlapping(
                            y_src.add(row * y_pitch),
                            dst_ptr.add(row * width),
                            width,
                        );
                    }
                }
                let uv_dst = dst_ptr.add(y_bytes);
                if uv_pitch == width {
                    ptr::copy_nonoverlapping(uv_src, uv_dst, uv_bytes);
                } else {
                    for row in 0..uv_h {
                        ptr::copy_nonoverlapping(
                            uv_src.add(row * uv_pitch),
                            uv_dst.add(row * width),
                            width,
                        );
                    }
                }
                // SAFETY: Every byte in `[0..y_bytes)` (Y) and `[y_bytes..total)` (UV)
                // has been initialized by `copy_nonoverlapping` above.
                data.set_len(total);
                Ok(DecodedYuvFrame {
                    data,
                    width: width as u32,
                    height: height as u32,
                    y_stride: width as u32,
                    uv_stride: width as u32,
                    format: YuvFormat::Nv12,
                    uv_offset: y_bytes as u32,
                    v_offset: 0,
                })
            } else if fmt == ffi::AVPixelFormat::AV_PIX_FMT_YUV420P as c_int {
                let y_pitch = usize::try_from(src_frame.linesize[0]).unwrap_or(0);
                let u_pitch = usize::try_from(src_frame.linesize[1]).unwrap_or(0);
                let v_pitch = usize::try_from(src_frame.linesize[2]).unwrap_or(0);
                let cw = width.div_ceil(2);
                let ch = height.div_ceil(2);
                if src_frame.data[0].is_null()
                    || src_frame.data[1].is_null()
                    || src_frame.data[2].is_null()
                    || y_pitch < width
                    || u_pitch < cw
                    || v_pitch < cw
                {
                    return Err("invalid YUV420P AVFrame planes".into());
                }
                let y_bytes = width
                    .checked_mul(height)
                    .ok_or_else(|| "YUV420P Y plane size overflows".to_string())?;
                let c_bytes = cw
                    .checked_mul(ch)
                    .ok_or_else(|| "YUV420P chroma plane size overflows".to_string())?;
                let total = c_bytes
                    .checked_mul(2)
                    .and_then(|uv| y_bytes.checked_add(uv))
                    .ok_or_else(|| "YUV420P buffer size overflows".to_string())?;
                let mut data = Vec::with_capacity(total);
                let dst_ptr = data.as_mut_ptr();
                if y_pitch == width {
                    ptr::copy_nonoverlapping(src_frame.data[0], dst_ptr, y_bytes);
                } else {
                    for row in 0..height {
                        ptr::copy_nonoverlapping(
                            src_frame.data[0].add(row * y_pitch),
                            dst_ptr.add(row * width),
                            width,
                        );
                    }
                }
                let u_dst = dst_ptr.add(y_bytes);
                let v_dst = dst_ptr.add(y_bytes + c_bytes);
                if u_pitch == cw && v_pitch == cw {
                    ptr::copy_nonoverlapping(src_frame.data[1], u_dst, c_bytes);
                    ptr::copy_nonoverlapping(src_frame.data[2], v_dst, c_bytes);
                } else {
                    for row in 0..ch {
                        ptr::copy_nonoverlapping(
                            src_frame.data[1].add(row * u_pitch),
                            u_dst.add(row * cw),
                            cw,
                        );
                        ptr::copy_nonoverlapping(
                            src_frame.data[2].add(row * v_pitch),
                            v_dst.add(row * cw),
                            cw,
                        );
                    }
                }
                // SAFETY: Every byte in `[0..y_bytes)` (Y), `[y_bytes..y_bytes + c_bytes)` (U),
                // and `[y_bytes + c_bytes..total)` (V) has been initialized above.
                data.set_len(total);
                Ok(DecodedYuvFrame {
                    data,
                    width: width as u32,
                    height: height as u32,
                    y_stride: width as u32,
                    uv_stride: cw as u32,
                    format: YuvFormat::I420,
                    uv_offset: y_bytes as u32,
                    v_offset: (y_bytes + c_bytes) as u32,
                })
            } else {
                Err(format!("unsupported YUV pixel format {fmt}"))
            }
        }
    }

    pub fn decode(&mut self, annex_b: &[u8]) -> Result<Option<DecodedFrame>, String> {
        if annex_b.is_empty() || annex_b.len() > i32::MAX as usize {
            return Err("invalid Annex-B packet length".into());
        }
        self.ensure_codec(annex_b)?;
        unsafe {
            let size = annex_b.len() as c_int;
            if ffi::av_new_packet(self.packet, size) < 0 {
                return Err("av_new_packet failed".into());
            }
            ptr::copy_nonoverlapping(annex_b.as_ptr(), (*self.packet).data, annex_b.len());
            self.timestamp += 1;
            (*self.packet).pts = self.timestamp;
            (*self.packet).dts = self.timestamp;
            let sent = ffi::avcodec_send_packet(self.ctx, self.packet);
            ffi::av_packet_unref(self.packet);
            if sent < 0 && sent != AVERROR_EAGAIN {
                return Err(format!("avcodec_send_packet failed: {sent}"));
            }

            let mut first: Option<DecodedFrame> = None;
            loop {
                ffi::av_frame_unref(self.frame);
                let received = ffi::avcodec_receive_frame(self.ctx, self.frame);
                if received == AVERROR_EAGAIN || received == AVERROR_EOF {
                    break;
                }
                if received < 0 {
                    return Err(format!("avcodec_receive_frame failed: {received}"));
                }
                let frame = self.convert()?;
                if first.is_none() {
                    first = Some(frame);
                }
            }
            Ok(first)
        }
    }

    unsafe fn convert(&mut self) -> Result<DecodedFrame, String> {
        unsafe {
            let format = (*self.frame).format;
            let hardware_frame = format == ffi::AVPixelFormat::AV_PIX_FMT_D3D11 as c_int;
            if hardware_frame {
                ffi::av_frame_unref(self.sw_frame);
                let transferred = ffi::av_hwframe_transfer_data(self.sw_frame, self.frame, 0);
                if transferred < 0 {
                    return Err(format!("av_hwframe_transfer_data failed: {transferred}"));
                }
                self.hardware = true;
                return self.convert_swscale(&*self.sw_frame);
            }
            self.hardware = false;
            match self.convert_swscale(&*self.frame) {
                Ok(frame) => Ok(frame),
                Err(_) => Self::convert_software(&*self.frame),
            }
        }
    }

    /// NV12/YUV420P -> RGBA in row bands, one thread per band. The scalar
    /// YUV math is simple enough that this beats a single-threaded swscale on
    /// multicore machines and has no slice restrictions.
    unsafe fn convert_swscale(&mut self, frame: &ffi::AVFrame) -> Result<DecodedFrame, String> {
        struct SendPtr<T>(*const T);
        unsafe impl<T> Send for SendPtr<T> {}
        impl<T> SendPtr<T> {
            fn get(&self) -> *const T {
                self.0
            }
        }

        let width = frame.width.max(0) as usize;
        let height = frame.height.max(0) as usize;
        if width == 0 || height == 0 {
            return Err("decoded frame has no size".into());
        }
        if width * height <= 1_200_000 {
            if let Some(frame) = unsafe { self.convert_small_sws(frame)? } {
                return Ok(frame);
            }
        }
        // Always prefer FFmpeg's AVX2 SIMD sws_scale when available; only fall
        // back to the Rust band converter if swscale rejects the format.
        if let Some(frame) = unsafe { self.convert_small_sws(frame)? } {
            return Ok(frame);
        }
        let format = frame.format;
        let nv12 = format == ffi::AVPixelFormat::AV_PIX_FMT_NV12 as i32;
        let planar = format == ffi::AVPixelFormat::AV_PIX_FMT_YUV420P as i32;
        if !nv12 && !planar {
            return Err(format!("unsupported decoded pixel format {format}"));
        }
        let stride = width * 4;
        let mut rgba = vec![255u8; stride * height];

        let y_plane = SendPtr(frame.data[0]);
        let u_plane = SendPtr(frame.data[1]);
        let v_plane = SendPtr(frame.data[2]);
        let y_stride = frame.linesize[0] as usize;
        let u_stride = frame.linesize[1] as usize;
        let v_stride = frame.linesize[2] as usize;

        let threads = std::thread::available_parallelism()
            .map(|n| n.get())
            .unwrap_or(1)
            .clamp(1, 8)
            .min(height);
        let rows_per_band = height.div_ceil(threads);
        let bands: Vec<(usize, &mut [u8])> = rgba
            .chunks_mut(rows_per_band * stride)
            .enumerate()
            .collect();

        std::thread::scope(|scope| {
            for (band, chunk) in bands {
                let y0 = band * rows_per_band;
                let rows = chunk.len() / stride;
                let y_plane = SendPtr(y_plane.get());
                let u_plane = SendPtr(u_plane.get());
                let v_plane = SendPtr(v_plane.get());
                scope.spawn(move || {
                    unsafe fn plane<'a>(pointer: *const u8, len: usize) -> &'a [u8] {
                        if pointer.is_null() || len == 0 {
                            &[]
                        } else {
                            unsafe { std::slice::from_raw_parts(pointer, len) }
                        }
                    }
                    let chroma_rows = (y0 + rows).div_ceil(2);
                    let y_slice = unsafe { plane(y_plane.get(), y_stride * (y0 + rows)) };
                    let u_slice = unsafe { plane(u_plane.get(), u_stride * chroma_rows) };
                    let v_slice = unsafe { plane(v_plane.get(), v_stride * chroma_rows) };
                    for local_row in 0..rows {
                        let row = y0 + local_row;
                        let out_row = &mut chunk[local_row * stride..(local_row + 1) * stride];
                        let y_row = &y_slice[row * y_stride..];
                        let (u_row, v_row) = if nv12 {
                            let uv_row = &u_slice[(row / 2) * u_stride..];
                            (uv_row, uv_row)
                        } else {
                            (&u_slice[(row / 2) * u_stride..], &v_slice[(row / 2) * v_stride..])
                        };
                        for col in 0..width {
                            let yy = i32::from(y_row[col]) - 16;
                            let (u, v) = if nv12 {
                                (
                                    i32::from(u_row[(col / 2) * 2]) - 128,
                                    i32::from(u_row[(col / 2) * 2 + 1]) - 128,
                                )
                            } else {
                                (
                                    i32::from(u_row[col / 2]) - 128,
                                    i32::from(v_row[col / 2]) - 128,
                                )
                            };
                            let c = (yy.max(0) * 298 + 128) >> 8;
                            let r = (c + ((409 * v) >> 8)).clamp(0, 255) as u8;
                            let g = (c - ((100 * u + 208 * v) >> 8)).clamp(0, 255) as u8;
                            let b = (c + ((516 * u) >> 8)).clamp(0, 255) as u8;
                            let i = col * 4;
                            out_row[i] = r;
                            out_row[i + 1] = g;
                            out_row[i + 2] = b;
                        }
                    }
                });
            }
        });
        Ok(DecodedFrame {
            rgba,
            width: width as u32,
            height: height as u32,
            stride: stride as u32,
        })
    }

    /// Small frames: single-threaded swscale beats per-band thread spawns.
    unsafe fn convert_small_sws(&mut self, frame: &ffi::AVFrame) -> Result<Option<DecodedFrame>, String> {
        unsafe {
            let (width, height) = (frame.width.max(0), frame.height.max(0));
            if width == 0 || height == 0 {
                return Err("decoded frame has no size".into());
            }
            let key = (width, height, frame.format);
            if self.sws_key != Some(key) {
                if !self.sws.is_null() {
                    ffi::sws_freeContext(self.sws);
                    self.sws = ptr::null_mut();
                }
                self.sws = ffi::sws_getContext(
                    width,
                    height,
                    std::mem::transmute::<i32, ffi::AVPixelFormat>(frame.format),
                    width,
                    height,
                    ffi::AVPixelFormat::AV_PIX_FMT_RGBA,
                    16,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null(),
                );
                self.sws_key = Some(key);
                if self.sws.is_null() {
                    return Ok(None);
                }
            }
            let stride = width as usize * 4;
            let mut rgba = vec![0u8; stride * height as usize];
            let mut dst_data: [*mut u8; 4] =
                [rgba.as_mut_ptr(), ptr::null_mut(), ptr::null_mut(), ptr::null_mut()];
            let mut dst_stride: [c_int; 4] = [stride as c_int, 0, 0, 0];
            let scaled = ffi::sws_scale(
                self.sws,
                frame.data.as_ptr() as *const *const u8,
                frame.linesize.as_ptr(),
                0,
                height,
                dst_data.as_mut_ptr(),
                dst_stride.as_mut_ptr(),
            );
            if scaled <= 0 {
                return Ok(None);
            }
            Ok(Some(DecodedFrame {
                rgba,
                width: width as u32,
                height: height as u32,
                stride: stride as u32,
            }))
        }
    }

    fn convert_software(frame: &ffi::AVFrame) -> Result<DecodedFrame, String> {
        let width = frame.width.max(0) as usize;
        let height = frame.height.max(0) as usize;
        if width == 0 || height == 0 {
            return Err("decoded frame has no size".into());
        }
        let format = frame.format;
        let mut rgba = vec![255u8; width * height * 4];
        if format == ffi::AVPixelFormat::AV_PIX_FMT_NV12 as c_int {
            let y_plane = unsafe { std::slice::from_raw_parts(frame.data[0], frame.linesize[0] as usize * height) };
            let uv_plane = unsafe {
                std::slice::from_raw_parts(
                    frame.data[1],
                    frame.linesize[1] as usize * height.div_ceil(2),
                )
            };
            let y_pitch = frame.linesize[0] as usize;
            let uv_pitch = frame.linesize[1] as usize;
            for row in 0..height {
                for col in 0..width {
                    let yy = i32::from(y_plane[row * y_pitch + col]) - 16;
                    let uv_index = (row / 2) * uv_pitch + (col / 2) * 2;
                    let u = i32::from(uv_plane[uv_index]) - 128;
                    let v = i32::from(uv_plane[uv_index + 1]) - 128;
                    let (r, g, b) = yuv_to_rgb(yy, u, v);
                    let i = (row * width + col) * 4;
                    rgba[i] = r;
                    rgba[i + 1] = g;
                    rgba[i + 2] = b;
                }
            }
        } else if format == ffi::AVPixelFormat::AV_PIX_FMT_YUV420P as c_int {
            let y_pitch = frame.linesize[0] as usize;
            let u_pitch = frame.linesize[1] as usize;
            let v_pitch = frame.linesize[2] as usize;
            let y_plane = unsafe { std::slice::from_raw_parts(frame.data[0], y_pitch * height) };
            let u_plane =
                unsafe { std::slice::from_raw_parts(frame.data[1], u_pitch * height.div_ceil(2)) };
            let v_plane =
                unsafe { std::slice::from_raw_parts(frame.data[2], v_pitch * height.div_ceil(2)) };
            for row in 0..height {
                for col in 0..width {
                    let yy = i32::from(y_plane[row * y_pitch + col]) - 16;
                    let u = i32::from(u_plane[(row / 2) * u_pitch + col / 2]) - 128;
                    let v = i32::from(v_plane[(row / 2) * v_pitch + col / 2]) - 128;
                    let (r, g, b) = yuv_to_rgb(yy, u, v);
                    let i = (row * width + col) * 4;
                    rgba[i] = r;
                    rgba[i + 1] = g;
                    rgba[i + 2] = b;
                }
            }
        } else {
            return Err(format!("unsupported decoded pixel format {format}"));
        }
        Ok(DecodedFrame {
            rgba,
            width: width as u32,
            height: height as u32,
            stride: (width * 4) as u32,
        })
    }
}

fn detect_codec_from_params(annex_b: &[u8]) -> Option<bool> {
    let mut index = 0usize;
    let mut hevc_param_mask = 0u8;
    while index + 3 < annex_b.len() {
        let start = if annex_b[index..].starts_with(&[0, 0, 0, 1]) {
            Some(index + 4)
        } else if annex_b[index..].starts_with(&[0, 0, 1]) {
            Some(index + 3)
        } else {
            None
        };
        if let Some(header) = start {
            if let Some(&byte0) = annex_b.get(header) {
                if (byte0 & 0x80) == 0 && matches!(byte0 & 0x1f, 7 | 8) {
                    return Some(false);
                }
                if let Some(&byte1) = annex_b.get(header + 1) {
                    let hevc_type = (byte0 >> 1) & 0x3f;
                    if (byte0 & 0x81) == 0
                        && (byte1 & 0xf8) == 0
                        && (byte1 & 0x07) >= 1
                        && matches!(hevc_type, 32 | 33 | 34)
                    {
                        hevc_param_mask |= 1u8 << (hevc_type - 32);
                        if hevc_param_mask.count_ones() >= 2 {
                            return Some(true);
                        }
                    }
                }
            }
            index = header;
            continue;
        }
        index += 1;
    }
    None
}

fn looks_like_hevc(annex_b: &[u8]) -> bool {
    detect_codec_from_params(annex_b).unwrap_or(false)
}

fn yuv_to_rgb(yy: i32, u: i32, v: i32) -> (u8, u8, u8) {
    let c = (yy.max(0) * 298 + 128) >> 8;
    let r = (c + ((409 * v) >> 8)).clamp(0, 255) as u8;
    let g = (c - ((100 * u + 208 * v) >> 8)).clamp(0, 255) as u8;
    let b = (c + ((516 * u) >> 8)).clamp(0, 255) as u8;
    (r, g, b)
}

impl Drop for FfmpegDecoder {
    fn drop(&mut self) {
        unsafe {
            if !self.sws.is_null() {
                ffi::sws_freeContext(self.sws);
            }
            ffi::av_frame_free(&mut self.sw_frame);
            ffi::av_frame_free(&mut self.frame);
            ffi::av_packet_free(&mut self.packet);
            ffi::avcodec_free_context(&mut self.ctx);
            if !self.hw_device.is_null() {
                ffi::av_buffer_unref(&mut self.hw_device);
            }
        }
    }
}

// Keep the C char import used for future device-name overrides.
#[allow(dead_code)]
const _: Option<*const c_char> = None;
#[allow(dead_code)]
const _: Option<*mut c_void> = None;

#[cfg(test)]
mod tests {
    use super::detect_codec_from_params;

    #[test]
    fn detect_codec_ignores_h264_slices_including_amf_0x41_p_frames() {
        // AMD AMF emits H.264 P-frame slices with NAL header 0x41 (nal_ref_idc=2, type=1).
        // Previously `(0x41 >> 1) & 0x3f == 32` falsely triggered HEVC VPS detection.
        let amf_p_frame = [0, 0, 0, 1, 0x41, 0x9a, 0x24, 0x6c, 0x41, 0x01];
        assert_eq!(detect_codec_from_params(&amf_p_frame), None);

        // Even if the byte after 0x41 happens to be 0x01, bit 0 of 0x41 is set.
        let amf_p_frame_with_01 = [0, 0, 0, 1, 0x41, 0x01, 0, 0, 0, 1, 0x43, 0x01];
        assert_eq!(detect_codec_from_params(&amf_p_frame_with_01), None);

        // H.264 IDR slice with nal_ref_idc=2 (0x45) or nal_ref_idc=3 (0x65).
        let h264_idr_45 = [0, 0, 0, 1, 0x45, 0x88, 0x84, 0x21];
        assert_eq!(detect_codec_from_params(&h264_idr_45), None);
        let h264_idr_65 = [0, 0, 1, 0x65, 0x88, 0x84, 0x21];
        assert_eq!(detect_codec_from_params(&h264_idr_65), None);
    }

    #[test]
    fn detect_codec_identifies_h264_sps_and_pps() {
        let h264_sps_pps = [
            0, 0, 0, 1, 0x67, 0x42, 0x00, 0x1e, // SPS
            0, 0, 0, 1, 0x68, 0xce, 0x3c, 0x80, // PPS
            0, 0, 0, 1, 0x65, 0x88, 0x84, 0x21, // IDR
        ];
        assert_eq!(detect_codec_from_params(&h264_sps_pps), Some(false));

        let h264_pps_only = [0, 0, 1, 0x68, 0xce, 0x3c, 0x80];
        assert_eq!(detect_codec_from_params(&h264_pps_only), Some(false));

        // Forbidden zero bit set must not match H.264 SPS.
        let invalid_forbidden = [0, 0, 0, 1, 0xe7, 0x42, 0x00, 0x1e];
        assert_eq!(detect_codec_from_params(&invalid_forbidden), None);
    }

    #[test]
    fn detect_codec_identifies_valid_hevc_param_sets() {
        // Valid HEVC VPS (0x40 0x01) + SPS (0x42 0x01) + PPS (0x44 0x01).
        let hevc_vps_sps_pps = [
            0, 0, 0, 1, 0x40, 0x01, 0x0c, 0x01, // VPS
            0, 0, 0, 1, 0x42, 0x01, 0x01, 0x01, // SPS
            0, 0, 0, 1, 0x44, 0x01, 0xc1, 0x72, // PPS
        ];
        assert_eq!(detect_codec_from_params(&hevc_vps_sps_pps), Some(true));

        // Two distinct HEVC param sets (SPS + PPS with 3-byte start codes) suffice.
        let hevc_sps_pps = [
            0, 0, 1, 0x42, 0x01, 0x01, // SPS
            0, 0, 1, 0x44, 0x01, 0xc1, // PPS
        ];
        assert_eq!(detect_codec_from_params(&hevc_sps_pps), Some(true));

        // A single HEVC parameter set type is not enough to trigger codec switch.
        let single_hevc_vps = [0, 0, 0, 1, 0x40, 0x01, 0x0c, 0x01];
        assert_eq!(detect_codec_from_params(&single_hevc_vps), None);

        // Invalid temporal_id_plus1 == 0 or non-zero nuh_layer_id must not match.
        let invalid_tid = [
            0, 0, 0, 1, 0x40, 0x00, 0x0c,
            0, 0, 0, 1, 0x42, 0x00, 0x01,
        ];
        assert_eq!(detect_codec_from_params(&invalid_tid), None);
        let nonzero_layer = [
            0, 0, 0, 1, 0x40, 0x09, 0x0c,
            0, 0, 0, 1, 0x42, 0x09, 0x01,
        ];
        assert_eq!(detect_codec_from_params(&nonzero_layer), None);
    }
}
