//! FFmpeg H.264 decoding with D3D11VA hardware acceleration (Windows).
//!
//! The decoder prefers the D3D11 hardware format reported by the decoder; if
//! hardware surfaces are unavailable the same FFmpeg decoder falls back to
//! software YUV420P output. Hardware frames are copied back to system memory
//! with av_hwframe_transfer_data and converted to RGBA.

use std::ffi::{c_char, c_int, c_void};
use std::ptr;

use ffmpeg_sys_next as ffi;

use crate::decode::h264::DecodedFrame;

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
            timestamp: 0,
            sws: ptr::null_mut(),
            sws_key: None,
        })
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
            Ok(())
        }
    }

    pub fn is_hardware(&self) -> bool {
        self.hardware
    }

    pub fn decode(&mut self, annex_b: &[u8]) -> Result<Option<DecodedFrame>, String> {
        if annex_b.is_empty() || annex_b.len() > i32::MAX as usize {
            return Err("invalid Annex-B packet length".into());
        }
        if !self.opened {
            let codec = if looks_like_hevc(annex_b) {
                ffi::AVCodecID::AV_CODEC_ID_HEVC
            } else {
                ffi::AVCodecID::AV_CODEC_ID_H264
            };
            self.open(codec)?;
        }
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
            if let Some(frame) = self.convert_small_sws(frame)? {
                return Ok(frame);
            }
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
                            std::slice::from_raw_parts(pointer, len)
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

fn looks_like_hevc(annex_b: &[u8]) -> bool {
    // Decide from the first parameter-set NAL: H.264 SPS/PPS headers are
    // 0x67/0x68 (forbidden bit clear, type 7/8); an HEVC VPS/SPS/PPS starts
    // with 0x40/0x42/0x44, whose low five bits are zero (invalid for H.264).
    let mut index = 0usize;
    while index + 3 < annex_b.len() {
        let start = if annex_b[index..].starts_with(&[0, 0, 0, 1]) {
            Some(index + 4)
        } else if annex_b[index..].starts_with(&[0, 0, 1]) {
            Some(index + 3)
        } else {
            None
        };
        if let Some(header) = start {
            if let Some(&byte) = annex_b.get(header) {
                let h264_type = byte & 0x1f;
                if matches!(h264_type, 7 | 8) {
                    return false;
                }
                if h264_type == 0 {
                    return true;
                }
            }
        }
        index += 1;
    }
    false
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
