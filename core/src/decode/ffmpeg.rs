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
        unsafe {
            // H.264 decoder; hardware output is negotiated through get_format.
            let codec = ffi::avcodec_find_decoder(ffi::AVCodecID::AV_CODEC_ID_H264);
            if codec.is_null() {
                return Err("ffmpeg has no H.264 decoder".into());
            }
            let ctx = ffi::avcodec_alloc_context3(codec);
            if ctx.is_null() {
                return Err("avcodec_alloc_context3 failed".into());
            }

            let mut hardware = false;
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
                hardware = true;
            } else {
                hw_device = ptr::null_mut();
            }

            let opened = ffi::avcodec_open2(ctx, codec, ptr::null_mut());
            if opened < 0 {
                let _ = ffi::avcodec_free_context(&mut { ctx });
                if !hw_device.is_null() {
                    ffi::av_buffer_unref(&mut { hw_device });
                }
                return Err(format!("avcodec_open2 failed: {opened}"));
            }
            let packet = ffi::av_packet_alloc();
            let frame = ffi::av_frame_alloc();
            let sw_frame = ffi::av_frame_alloc();
            if packet.is_null() || frame.is_null() || sw_frame.is_null() {
                return Err("ffmpeg frame allocation failed".into());
            }
            Ok(Self {
                ctx,
                packet,
                frame,
                sw_frame,
                hw_device,
                hardware,
                timestamp: 0,
                sws: ptr::null_mut(),
                sws_key: None,
            })
        }
    }

    pub fn is_hardware(&self) -> bool {
        self.hardware
    }

    pub fn decode(&mut self, annex_b: &[u8]) -> Result<Option<DecodedFrame>, String> {
        if annex_b.is_empty() || annex_b.len() > i32::MAX as usize {
            return Err("invalid Annex-B packet length".into());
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

    /// NV12/YUV420P -> RGBA through libswscale (SIMD-optimized).
    unsafe fn convert_swscale(&mut self, frame: &ffi::AVFrame) -> Result<DecodedFrame, String> {
        let width = frame.width.max(0);
        let height = frame.height.max(0);
        if width == 0 || height == 0 {
            return Err("decoded frame has no size".into());
        }
        let key = (width, height, frame.format);
        if self.sws_key != Some(key) {
            if !self.sws.is_null() {
                ffi::sws_freeContext(self.sws);
            }
            self.sws = ffi::sws_getContext(
                width,
                height,
                unsafe { std::mem::transmute::<i32, ffi::AVPixelFormat>(frame.format) },
                width,
                height,
                ffi::AVPixelFormat::AV_PIX_FMT_RGBA,
                16, // SWS_POINT (nearest, fastest)
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null(),
            );
            self.sws_key = Some(key);
            if self.sws.is_null() {
                return Err("sws_getContext failed".into());
            }
        }
        let stride = width as usize * 4;
        let mut rgba = vec![0u8; stride * height as usize];
        let src_data = frame.data.as_ptr() as *const *const u8;
        let src_stride = frame.linesize.as_ptr();
        let mut dst_data: [*mut u8; 4] = [rgba.as_mut_ptr(), ptr::null_mut(), ptr::null_mut(), ptr::null_mut()];
        let mut dst_stride: [c_int; 4] = [stride as c_int, 0, 0, 0];
        let scaled = ffi::sws_scale(
            self.sws,
            src_data,
            src_stride,
            0,
            height,
            dst_data.as_mut_ptr(),
            dst_stride.as_mut_ptr(),
        );
        if scaled <= 0 {
            return Err("sws_scale failed".into());
        }
        Ok(DecodedFrame {
            rgba,
            width: width as u32,
            height: height as u32,
            stride: stride as u32,
        })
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
