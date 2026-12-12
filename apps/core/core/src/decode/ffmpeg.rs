//! FFmpeg multi-codec decoding (H.264 / HEVC / AV1) with Windows hardware
//! acceleration (D3D11VA -> D3D12VA -> DXVA2 -> CUDA -> FFmpeg SW), optional
//! D3D11VA -> WGL_NV_DX_interop2 GPU zero-copy output, and pooled YUV buffers.

use std::ffi::{c_char, c_int, c_void};
use std::mem::ManuallyDrop;
use std::ptr;
use std::sync::Arc;

use ::windows::Win32::Foundation::RECT;
use ::windows::Win32::Graphics::Direct3D11::{
    D3D11_BIND_RENDER_TARGET, D3D11_BIND_SHADER_RESOURCE, D3D11_TEX2D_VPIV, D3D11_TEX2D_VPOV,
    D3D11_TEXTURE2D_DESC, D3D11_USAGE_DEFAULT, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE,
    D3D11_VIDEO_PROCESSOR_COLOR_SPACE, D3D11_VIDEO_PROCESSOR_CONTENT_DESC,
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC, D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC_0,
    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC, D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC_0,
    D3D11_VIDEO_PROCESSOR_STREAM, D3D11_VIDEO_USAGE_PLAYBACK_NORMAL,
    D3D11_VPIV_DIMENSION_TEXTURE2D, D3D11_VPOV_DIMENSION_TEXTURE2D, ID3D11Device,
    ID3D11DeviceContext, ID3D11Texture2D, ID3D11VideoContext, ID3D11VideoDevice,
    ID3D11VideoProcessor, ID3D11VideoProcessorEnumerator, ID3D11VideoProcessorOutputView,
};
use ::windows::Win32::Graphics::Dxgi::Common::{
    DXGI_FORMAT_R8G8B8A8_UNORM, DXGI_RATIONAL, DXGI_SAMPLE_DESC,
};
use ::windows::core::Interface;
use ffmpeg_sys_next as ffi;

use crate::decode::h264::{
    CodecHint, ColorMatrix, ColorRange, DecodeError, DecodedFrame, DecodedYuvFrame, GpuFrameLease,
    YuvFormat, acquire_frame_buffer,
};

const AVERROR_EAGAIN: c_int = -11;
const AVERROR_EOF: c_int = -541_478_725;
const SWS_BILINEAR_FLAG: c_int = 2;

/// Protocol video header color flags (subset of 30B frame header `flags`).
pub const COLOR_FLAG_BT709: u32 = 0x20;
pub const COLOR_FLAG_FULL_RANGE: u32 = 0x40;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum HwBackend {
    None,
    D3d11va,
    D3d12va,
    Dxva2,
    Cuda,
}

impl HwBackend {
    fn hw_device_type(self) -> Option<ffi::AVHWDeviceType> {
        match self {
            Self::None => None,
            Self::D3d11va => Some(ffi::AVHWDeviceType::AV_HWDEVICE_TYPE_D3D11VA),
            Self::D3d12va => Some(ffi::AVHWDeviceType::AV_HWDEVICE_TYPE_D3D12VA),
            Self::Dxva2 => Some(ffi::AVHWDeviceType::AV_HWDEVICE_TYPE_DXVA2),
            Self::Cuda => Some(ffi::AVHWDeviceType::AV_HWDEVICE_TYPE_CUDA),
        }
    }

    fn pix_fmt(self) -> ffi::AVPixelFormat {
        match self {
            Self::None => ffi::AVPixelFormat::AV_PIX_FMT_NONE,
            Self::D3d11va => ffi::AVPixelFormat::AV_PIX_FMT_D3D11,
            Self::D3d12va => ffi::AVPixelFormat::AV_PIX_FMT_D3D12,
            Self::Dxva2 => ffi::AVPixelFormat::AV_PIX_FMT_DXVA2_VLD,
            Self::Cuda => ffi::AVPixelFormat::AV_PIX_FMT_CUDA,
        }
    }

    fn label(self) -> &'static str {
        match self {
            Self::None => "FFmpeg-SW",
            Self::D3d11va => "D3D11VA",
            Self::D3d12va => "D3D12VA",
            Self::Dxva2 => "DXVA2",
            Self::Cuda => "CUDA",
        }
    }
}

/// Public ABI layout of FFmpeg's `AVD3D11VADeviceContext` (`libavutil/hwcontext_d3d11va.h`).
#[repr(C)]
struct AvD3d11vaDeviceContext {
    device: *mut c_void,
    device_context: *mut c_void,
    video_device: *mut c_void,
    video_context: *mut c_void,
    lock: Option<unsafe extern "C" fn(*mut c_void)>,
    unlock: Option<unsafe extern "C" fn(*mut c_void)>,
    lock_ctx: *mut c_void,
}

struct D3d11ContextLock {
    unlock: Option<unsafe extern "C" fn(*mut c_void)>,
    lock_ctx: *mut c_void,
}

impl D3d11ContextLock {
    unsafe fn acquire(hwctx: &AvD3d11vaDeviceContext) -> Self {
        if let Some(lock_fn) = hwctx.lock {
            unsafe { lock_fn(hwctx.lock_ctx) };
        }
        Self {
            unlock: hwctx.unlock,
            lock_ctx: hwctx.lock_ctx,
        }
    }
}

impl Drop for D3d11ContextLock {
    fn drop(&mut self) {
        if let Some(unlock_fn) = self.unlock {
            unsafe { unlock_fn(self.lock_ctx) };
        }
    }
}

/// Single-slice RGBA8 D3D11 texture shared directly with OpenGL via `WGL_NV_DX_interop2`.
pub struct D3d11InteropSlot {
    texture: ID3D11Texture2D,
    output_view: ID3D11VideoProcessorOutputView,
    raw_device: *mut c_void,
    raw_texture: *mut c_void,
}

unsafe impl Send for D3d11InteropSlot {}
unsafe impl Sync for D3d11InteropSlot {}

/// Releases an `Arc<D3d11InteropSlot>` previously passed across FFI as an opaque pointer.
pub unsafe fn release_gpu_frame_owner(owner: *mut c_void) {
    if !owner.is_null() {
        drop(unsafe { Arc::from_raw(owner.cast::<D3d11InteropSlot>()) });
    }
}

struct D3d11InteropBlitter {
    raw_device: *mut c_void,
    width: u32,
    height: u32,
    video_device: ID3D11VideoDevice,
    video_context: ID3D11VideoContext,
    enumerator: ID3D11VideoProcessorEnumerator,
    processor: ID3D11VideoProcessor,
    slots: [Arc<D3d11InteropSlot>; 2],
    next_slot: usize,
    last_color_key: Option<(ColorMatrix, ColorRange)>,
}

unsafe impl Send for D3d11InteropBlitter {}

impl D3d11InteropBlitter {
    unsafe fn new(
        device: &ID3D11Device,
        context: &ID3D11DeviceContext,
        raw_device: *mut c_void,
        width: u32,
        height: u32,
    ) -> Option<Self> {
        let video_device: ID3D11VideoDevice = device.cast().ok()?;
        let video_context: ID3D11VideoContext = context.cast().ok()?;
        let content_desc = D3D11_VIDEO_PROCESSOR_CONTENT_DESC {
            InputFrameFormat: D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE,
            InputFrameRate: DXGI_RATIONAL {
                Numerator: 60,
                Denominator: 1,
            },
            InputWidth: width,
            InputHeight: height,
            OutputFrameRate: DXGI_RATIONAL {
                Numerator: 60,
                Denominator: 1,
            },
            OutputWidth: width,
            OutputHeight: height,
            Usage: D3D11_VIDEO_USAGE_PLAYBACK_NORMAL,
        };
        let enumerator =
            unsafe { video_device.CreateVideoProcessorEnumerator(&content_desc) }.ok()?;
        let processor = unsafe { video_device.CreateVideoProcessor(&enumerator, 0) }.ok()?;

        let make_slot = || -> Option<Arc<D3d11InteropSlot>> {
            let desc = D3D11_TEXTURE2D_DESC {
                Width: width,
                Height: height,
                MipLevels: 1,
                ArraySize: 1,
                Format: DXGI_FORMAT_R8G8B8A8_UNORM,
                SampleDesc: DXGI_SAMPLE_DESC {
                    Count: 1,
                    Quality: 0,
                },
                Usage: D3D11_USAGE_DEFAULT,
                BindFlags: (D3D11_BIND_RENDER_TARGET.0 | D3D11_BIND_SHADER_RESOURCE.0) as u32,
                CPUAccessFlags: 0,
                MiscFlags: 0,
            };
            let mut tex = None;
            unsafe { device.CreateTexture2D(&desc, None, Some(&mut tex)) }.ok()?;
            let texture = tex?;
            let out_desc = D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC {
                ViewDimension: D3D11_VPOV_DIMENSION_TEXTURE2D,
                Anonymous: D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC_0 {
                    Texture2D: D3D11_TEX2D_VPOV { MipSlice: 0 },
                },
            };
            let mut out_view = None;
            unsafe {
                video_device.CreateVideoProcessorOutputView(
                    &texture,
                    &enumerator,
                    &out_desc,
                    Some(&mut out_view),
                )
            }
            .ok()?;
            let output_view = out_view?;
            let raw_texture = texture.as_raw();
            Some(Arc::new(D3d11InteropSlot {
                texture,
                output_view,
                raw_device,
                raw_texture,
            }))
        };

        let slot0 = make_slot()?;
        let slot1 = make_slot()?;

        let rect = RECT {
            left: 0,
            top: 0,
            right: width as i32,
            bottom: height as i32,
        };
        unsafe {
            video_context.VideoProcessorSetStreamSourceRect(&processor, 0, true, Some(&rect));
            video_context.VideoProcessorSetStreamDestRect(&processor, 0, true, Some(&rect));
            video_context.VideoProcessorSetOutputTargetRect(&processor, true, Some(&rect));
        }

        Some(Self {
            raw_device,
            width,
            height,
            video_device,
            video_context,
            enumerator,
            processor,
            slots: [slot0, slot1],
            next_slot: 0,
            last_color_key: None,
        })
    }

    unsafe fn blit(
        &mut self,
        context: &ID3D11DeviceContext,
        src_texture: &ID3D11Texture2D,
        array_slice: u32,
        matrix: ColorMatrix,
        range: ColorRange,
    ) -> Option<GpuFrameLease> {
        let color_key = (matrix, range);
        if self.last_color_key != Some(color_key) {
            let bt709_bit = u32::from(matrix == ColorMatrix::Bt709) << 2;
            let nominal_range = if range == ColorRange::Full { 2u32 } else { 1u32 } << 4;
            let cs = D3D11_VIDEO_PROCESSOR_COLOR_SPACE {
                _bitfield: bt709_bit | nominal_range,
            };
            unsafe {
                self.video_context
                    .VideoProcessorSetStreamColorSpace(&self.processor, 0, &cs);
            }
            self.last_color_key = Some(color_key);
        }

        let in_desc = D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC {
            FourCC: 0,
            ViewDimension: D3D11_VPIV_DIMENSION_TEXTURE2D,
            Anonymous: D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC_0 {
                Texture2D: D3D11_TEX2D_VPIV {
                    MipSlice: 0,
                    ArraySlice: array_slice,
                },
            },
        };
        let mut input_view = None;
        unsafe {
            self.video_device.CreateVideoProcessorInputView(
                src_texture,
                &self.enumerator,
                &in_desc,
                Some(&mut input_view),
            )
        }
        .ok()?;
        let input_view = input_view?;

        let slot_idx = self.next_slot;
        self.next_slot = (self.next_slot + 1) % self.slots.len();
        let slot = Arc::clone(&self.slots[slot_idx]);

        let mut stream = D3D11_VIDEO_PROCESSOR_STREAM {
            Enable: true.into(),
            pInputSurface: ManuallyDrop::new(Some(input_view)),
            ..Default::default()
        };
        let blt_res = unsafe {
            self.video_context.VideoProcessorBlt(
                &self.processor,
                &slot.output_view,
                0,
                std::slice::from_ref(&stream),
            )
        };
        unsafe {
            ManuallyDrop::drop(&mut stream.pInputSurface);
        }
        if blt_res.is_err() {
            return None;
        }
        // Flush so the blit is queued before WGL_NV_DX_interop2 locks the texture.
        unsafe {
            context.Flush();
        }
        let d3d11_device = slot.raw_device;
        let d3d11_texture = slot.raw_texture;
        let _keep_tex_ref = &slot.texture;
        let owner = Arc::into_raw(slot).cast::<c_void>().cast_mut();
        Some(GpuFrameLease {
            d3d11_device,
            d3d11_texture,
            d3d11_slice: 0,
            owner,
        })
    }
}

pub struct FfmpegDecoder {
    ctx: *mut ffi::AVCodecContext,
    packet: *mut ffi::AVPacket,
    frame: *mut ffi::AVFrame,
    sw_frame: *mut ffi::AVFrame,
    hw_device: *mut ffi::AVBufferRef,
    hw_backend: HwBackend,
    hardware: bool,
    opened: bool,
    codec: CodecHint,
    timestamp: i64,
    sws: *mut ffi::SwsContext,
    sws_key: Option<(i32, i32, i32, i32)>,
    interop: Option<D3d11InteropBlitter>,
}

unsafe impl Send for FfmpegDecoder {}

unsafe extern "C" fn choose_format(
    ctx: *mut ffi::AVCodecContext,
    list: *const ffi::AVPixelFormat,
) -> ffi::AVPixelFormat {
    if list.is_null() {
        return ffi::AVPixelFormat::AV_PIX_FMT_NONE;
    }
    let preferred_hw = if !ctx.is_null() {
        let opaque = unsafe { (*ctx).opaque };
        if !opaque.is_null() {
            let fmt_raw = opaque as isize as i32;
            pix_fmt_from_c_int(fmt_raw).unwrap_or(ffi::AVPixelFormat::AV_PIX_FMT_NONE)
        } else {
            ffi::AVPixelFormat::AV_PIX_FMT_D3D11
        }
    } else {
        ffi::AVPixelFormat::AV_PIX_FMT_D3D11
    };

    let mut fallback_nv12_420 = ffi::AVPixelFormat::AV_PIX_FMT_NONE;
    let mut fallback_any = ffi::AVPixelFormat::AV_PIX_FMT_NONE;
    let mut index = 0usize;
    loop {
        let format = unsafe { *list.add(index) };
        if format == ffi::AVPixelFormat::AV_PIX_FMT_NONE || index > 64 {
            break;
        }
        if preferred_hw != ffi::AVPixelFormat::AV_PIX_FMT_NONE && format == preferred_hw {
            return format;
        }
        if matches!(
            format,
            ffi::AVPixelFormat::AV_PIX_FMT_NV12
                | ffi::AVPixelFormat::AV_PIX_FMT_YUV420P
                | ffi::AVPixelFormat::AV_PIX_FMT_P010LE
                | ffi::AVPixelFormat::AV_PIX_FMT_YUV444P
        ) && fallback_nv12_420 == ffi::AVPixelFormat::AV_PIX_FMT_NONE
        {
            fallback_nv12_420 = format;
        }
        if fallback_any == ffi::AVPixelFormat::AV_PIX_FMT_NONE {
            fallback_any = format;
        }
        index += 1;
    }
    if fallback_nv12_420 != ffi::AVPixelFormat::AV_PIX_FMT_NONE {
        fallback_nv12_420
    } else {
        fallback_any
    }
}

fn pix_fmt_from_c_int(fmt: c_int) -> Option<ffi::AVPixelFormat> {
    const CANDIDATES: &[ffi::AVPixelFormat] = &[
        ffi::AVPixelFormat::AV_PIX_FMT_YUV420P,
        ffi::AVPixelFormat::AV_PIX_FMT_NV12,
        ffi::AVPixelFormat::AV_PIX_FMT_YUVJ420P,
        ffi::AVPixelFormat::AV_PIX_FMT_P010LE,
        ffi::AVPixelFormat::AV_PIX_FMT_YUV420P10LE,
        ffi::AVPixelFormat::AV_PIX_FMT_YUV422P,
        ffi::AVPixelFormat::AV_PIX_FMT_YUV444P,
        ffi::AVPixelFormat::AV_PIX_FMT_YUVJ444P,
        ffi::AVPixelFormat::AV_PIX_FMT_YUV444P10LE,
        ffi::AVPixelFormat::AV_PIX_FMT_GBRP,
        ffi::AVPixelFormat::AV_PIX_FMT_RGBA,
        ffi::AVPixelFormat::AV_PIX_FMT_BGRA,
        ffi::AVPixelFormat::AV_PIX_FMT_D3D11,
        ffi::AVPixelFormat::AV_PIX_FMT_D3D12,
        ffi::AVPixelFormat::AV_PIX_FMT_DXVA2_VLD,
        ffi::AVPixelFormat::AV_PIX_FMT_CUDA,
    ];
    CANDIDATES.iter().copied().find(|&f| f as c_int == fmt)
}

fn is_hw_pix_fmt(fmt: c_int) -> bool {
    fmt == ffi::AVPixelFormat::AV_PIX_FMT_D3D11 as c_int
        || fmt == ffi::AVPixelFormat::AV_PIX_FMT_D3D12 as c_int
        || fmt == ffi::AVPixelFormat::AV_PIX_FMT_DXVA2_VLD as c_int
        || fmt == ffi::AVPixelFormat::AV_PIX_FMT_CUDA as c_int
}

impl FfmpegDecoder {
    pub fn new() -> Result<Self, String> {
        Ok(Self {
            ctx: ptr::null_mut(),
            packet: ptr::null_mut(),
            frame: ptr::null_mut(),
            sw_frame: ptr::null_mut(),
            hw_device: ptr::null_mut(),
            hw_backend: HwBackend::None,
            hardware: false,
            opened: false,
            codec: CodecHint::Auto,
            timestamp: 0,
            sws: ptr::null_mut(),
            sws_key: None,
            interop: None,
        })
    }

    pub(crate) fn supports_hevc() -> bool {
        static SUPPORTED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
        *SUPPORTED.get_or_init(|| {
            Self::new().is_ok_and(|mut decoder| decoder.open(CodecHint::Hevc, false).is_ok())
        })
    }

    pub fn is_hevc(&self) -> bool {
        self.codec == CodecHint::Hevc
    }

    pub fn codec_hint(&self) -> CodecHint {
        self.codec
    }

    pub fn is_hardware(&self) -> bool {
        self.hardware
    }

    pub fn hw_backend_name(&self) -> &'static str {
        if self.hardware {
            self.hw_backend.label()
        } else {
            "FFmpeg-SW"
        }
    }

    pub fn flush(&mut self) {
        if self.opened && !self.ctx.is_null() {
            unsafe {
                ffi::avcodec_flush_buffers(self.ctx);
            }
        }
    }

    fn reset_codec(&mut self) {
        self.interop = None;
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
        self.hw_backend = HwBackend::None;
    }

    fn av_codec_id(codec: CodecHint) -> ffi::AVCodecID {
        match codec {
            CodecHint::Hevc => ffi::AVCodecID::AV_CODEC_ID_HEVC,
            CodecHint::Av1 => ffi::AVCodecID::AV_CODEC_ID_AV1,
            CodecHint::H264 | CodecHint::Auto => ffi::AVCodecID::AV_CODEC_ID_H264,
        }
    }

    fn find_decoder(codec: CodecHint) -> *const ffi::AVCodec {
        unsafe {
            if codec == CodecHint::Av1 {
                // Prefer libdav1d for software AV1 speed when HW is unavailable,
                // falling back to native FFmpeg av1 decoder (which supports D3D11VA).
                let native = ffi::avcodec_find_decoder(ffi::AVCodecID::AV_CODEC_ID_AV1);
                if !native.is_null() {
                    return native;
                }
            }
            ffi::avcodec_find_decoder(Self::av_codec_id(codec))
        }
    }

    fn open(&mut self, codec: CodecHint, allow_hw: bool) -> Result<(), DecodeError> {
        let normalized = match codec {
            CodecHint::Auto => CodecHint::H264,
            other => other,
        };
        let decoder = Self::find_decoder(normalized);
        if decoder.is_null() {
            return Err(DecodeError::InitFailed(format!(
                "ffmpeg has no decoder for {normalized:?}"
            )));
        }

        // Probe hardware backends in priority order; always allow clean FFmpeg SW fallback.
        let candidates: &[HwBackend] = if allow_hw {
            &[
                HwBackend::D3d11va,
                HwBackend::D3d12va,
                HwBackend::Dxva2,
                HwBackend::Cuda,
                HwBackend::None,
            ]
        } else {
            &[HwBackend::None]
        };

        let mut last_err = String::from("avcodec_open2 failed");
        for &backend in candidates {
            match self.try_open_backend(normalized, decoder, backend) {
                Ok(()) => return Ok(()),
                Err(err) => {
                    last_err = err;
                }
            }
        }
        Err(DecodeError::InitFailed(last_err))
    }

    fn try_open_backend(
        &mut self,
        codec: CodecHint,
        decoder: *const ffi::AVCodec,
        backend: HwBackend,
    ) -> Result<(), String> {
        unsafe {
            let mut hw_device: *mut ffi::AVBufferRef = ptr::null_mut();
            if let Some(dev_type) = backend.hw_device_type() {
                let created = ffi::av_hwdevice_ctx_create(
                    &mut hw_device,
                    dev_type,
                    ptr::null(),
                    ptr::null_mut(),
                    0,
                );
                if created < 0 || hw_device.is_null() {
                    return Err(format!("hwdevice {:?} unavailable ({created})", backend));
                }
            }

            let ctx = ffi::avcodec_alloc_context3(decoder);
            if ctx.is_null() {
                if !hw_device.is_null() {
                    ffi::av_buffer_unref(&mut hw_device);
                }
                return Err("avcodec_alloc_context3 failed".into());
            }

            // Low latency: slice-level threading (zero frame-delay buffering).
            (*ctx).flags |= ffi::AV_CODEC_FLAG_LOW_DELAY as i32;
            (*ctx).flags2 |= ffi::AV_CODEC_FLAG2_FAST as i32;
            (*ctx).thread_type = 2; // FF_THREAD_SLICE
            (*ctx).thread_count = std::thread::available_parallelism()
                .map(|n| n.get().clamp(1, 8) as c_int)
                .unwrap_or(4);

            if !hw_device.is_null() {
                (*ctx).hw_device_ctx = ffi::av_buffer_ref(hw_device);
                (*ctx).extra_hw_frames = 4;
                (*ctx).opaque = (backend.pix_fmt() as c_int) as isize as *mut c_void;
                (*ctx).get_format = Some(choose_format);
            }

            let opened = ffi::avcodec_open2(ctx, decoder, ptr::null_mut());
            if opened < 0 {
                let mut ctx_slot = ctx;
                ffi::avcodec_free_context(&mut ctx_slot);
                if !hw_device.is_null() {
                    ffi::av_buffer_unref(&mut hw_device);
                }
                return Err(format!("avcodec_open2 ({backend:?}) failed: {opened}"));
            }

            let packet = ffi::av_packet_alloc();
            let frame = ffi::av_frame_alloc();
            let sw_frame = ffi::av_frame_alloc();
            if packet.is_null() || frame.is_null() || sw_frame.is_null() {
                let mut pkt_slot = packet;
                let mut frm_slot = frame;
                let mut sw_slot = sw_frame;
                let mut ctx_slot = ctx;
                ffi::av_packet_free(&mut pkt_slot);
                ffi::av_frame_free(&mut frm_slot);
                ffi::av_frame_free(&mut sw_slot);
                ffi::avcodec_free_context(&mut ctx_slot);
                if !hw_device.is_null() {
                    ffi::av_buffer_unref(&mut hw_device);
                }
                return Err("ffmpeg frame allocation failed".into());
            }

            self.ctx = ctx;
            self.packet = packet;
            self.frame = frame;
            self.sw_frame = sw_frame;
            self.hw_device = hw_device;
            self.hw_backend = backend;
            self.hardware = backend != HwBackend::None;
            self.opened = true;
            self.codec = codec;
            Ok(())
        }
    }

    fn ensure_codec(&mut self, annex_b: &[u8], hint: CodecHint) -> Result<(), DecodeError> {
        if hint != CodecHint::Auto {
            if self.opened && self.codec != hint {
                self.reset_codec();
            }
            if !self.opened {
                self.open(hint, true)?;
            }
            return Ok(());
        }

        // Legacy fallback when the transport header carries CODEC_ID == 0.
        let detected = detect_codec_from_params(annex_b);
        if self.opened {
            if let Some(want_hevc) = detected {
                let target = if want_hevc {
                    CodecHint::Hevc
                } else {
                    CodecHint::H264
                };
                if target != self.codec {
                    self.reset_codec();
                }
            }
        }
        if !self.opened {
            let want_hevc = detected.unwrap_or(false);
            let target = if want_hevc {
                CodecHint::Hevc
            } else {
                CodecHint::H264
            };
            self.open(target, true)?;
        }
        Ok(())
    }

    /// Sends a packet and drains all decoded frames, keeping ONLY the latest
    /// `AVFrame` in `self.frame` before doing any GPU readback or conversion.
    /// Correctly handles `AVERROR_EAGAIN` by draining first and retrying send.
    unsafe fn send_and_drain(&mut self, annex_b: &[u8]) -> Result<bool, DecodeError> {
        unsafe {
            let size = annex_b.len() as c_int;
            if ffi::av_new_packet(self.packet, size) < 0 {
                return Err(DecodeError::Recoverable("av_new_packet failed".into()));
            }
            ptr::copy_nonoverlapping(annex_b.as_ptr(), (*self.packet).data, annex_b.len());
            self.timestamp += 1;
            (*self.packet).pts = self.timestamp;
            (*self.packet).dts = self.timestamp;

            let mut got_frame = false;
            let mut sent = ffi::avcodec_send_packet(self.ctx, self.packet);
            if sent == AVERROR_EAGAIN {
                // Drain output queue first, then resend the same packet so it is never dropped.
                got_frame |= self.drain_latest_frame()?;
                sent = ffi::avcodec_send_packet(self.ctx, self.packet);
            }
            ffi::av_packet_unref(self.packet);

            if sent < 0 && sent != AVERROR_EAGAIN {
                return Err(DecodeError::Recoverable(format!(
                    "avcodec_send_packet failed: {sent}"
                )));
            }
            got_frame |= self.drain_latest_frame()?;
            Ok(got_frame)
        }
    }

    unsafe fn drain_latest_frame(&mut self) -> Result<bool, DecodeError> {
        unsafe {
            let mut got_any = false;
            loop {
                let tmp = ffi::av_frame_alloc();
                if tmp.is_null() {
                    return Err(DecodeError::Recoverable("av_frame_alloc failed".into()));
                }
                let received = ffi::avcodec_receive_frame(self.ctx, tmp);
                if received == AVERROR_EAGAIN || received == AVERROR_EOF {
                    let mut slot = tmp;
                    ffi::av_frame_free(&mut slot);
                    break;
                }
                if received < 0 {
                    let mut slot = tmp;
                    ffi::av_frame_free(&mut slot);
                    return Err(DecodeError::Recoverable(format!(
                        "avcodec_receive_frame failed: {received}"
                    )));
                }
                // Replace `self.frame` with the newest decoded frame (no wasted transfer on stale frames).
                ffi::av_frame_unref(self.frame);
                ffi::av_frame_move_ref(self.frame, tmp);
                let mut slot = tmp;
                ffi::av_frame_free(&mut slot);
                got_any = true;
            }
            Ok(got_any)
        }
    }

    fn resolve_color_info(frame: &ffi::AVFrame, color_flags: u32) -> (ColorMatrix, ColorRange) {
        let matrix = if (color_flags & COLOR_FLAG_BT709) != 0
            || frame.colorspace == ffi::AVColorSpace::AVCOL_SPC_BT709
        {
            ColorMatrix::Bt709
        } else {
            ColorMatrix::Bt601
        };
        let is_jpeg_fmt = frame.format == ffi::AVPixelFormat::AV_PIX_FMT_YUVJ420P as c_int
            || frame.format == ffi::AVPixelFormat::AV_PIX_FMT_YUVJ444P as c_int;
        let range = if (color_flags & COLOR_FLAG_FULL_RANGE) != 0
            || is_jpeg_fmt
            || frame.color_range == ffi::AVColorRange::AVCOL_RANGE_JPEG
        {
            ColorRange::Full
        } else {
            ColorRange::Limited
        };
        (matrix, range)
    }

    pub fn decode_yuv(&mut self, annex_b: &[u8]) -> Result<Option<DecodedYuvFrame>, DecodeError> {
        self.decode_yuv_ex(annex_b, CodecHint::Auto, 0, false)
    }

    /// Decodes an access unit into either a zero-copy D3D11 RGBA texture
    /// (`prefer_d3d11 && D3D11VA`) or pooled NV12/I420/P010/YUV444 planes.
    pub fn decode_yuv_ex(
        &mut self,
        annex_b: &[u8],
        codec_hint: CodecHint,
        color_flags: u32,
        prefer_d3d11: bool,
    ) -> Result<Option<DecodedYuvFrame>, DecodeError> {
        if annex_b.is_empty() || annex_b.len() > i32::MAX as usize {
            return Err(DecodeError::InvalidInput(
                "invalid Annex-B packet length".into(),
            ));
        }
        self.ensure_codec(annex_b, codec_hint)?;
        unsafe {
            if !self.send_and_drain(annex_b)? {
                return Ok(None);
            }
            self.extract_yuv(color_flags, prefer_d3d11).map(Some)
        }
    }

    unsafe fn try_d3d11_zero_copy(
        &mut self,
        matrix: ColorMatrix,
        range: ColorRange,
    ) -> Option<DecodedYuvFrame> {
        unsafe {
            if self.hw_backend != HwBackend::D3d11va || self.hw_device.is_null() {
                return None;
            }
            let raw_tex = (*self.frame).data[0].cast::<c_void>();
            if raw_tex.is_null() {
                return None;
            }
            let array_slice = (*self.frame).data[1] as usize as u32;
            let width = (*self.frame).width.max(0) as u32;
            let height = (*self.frame).height.max(0) as u32;
            if width == 0 || height == 0 {
                return None;
            }

            let hw_dev_ctx = (*self.hw_device).data.cast::<ffi::AVHWDeviceContext>();
            if hw_dev_ctx.is_null() || (*hw_dev_ctx).hwctx.is_null() {
                return None;
            }
            let d3d_ctx = &*(*hw_dev_ctx).hwctx.cast::<AvD3d11vaDeviceContext>();
            if d3d_ctx.device.is_null() || d3d_ctx.device_context.is_null() {
                return None;
            }

            let _guard = D3d11ContextLock::acquire(d3d_ctx);
            let device = ManuallyDrop::new(ID3D11Device::from_raw(d3d_ctx.device));
            let context = ManuallyDrop::new(ID3D11DeviceContext::from_raw(d3d_ctx.device_context));
            let src_texture = ManuallyDrop::new(ID3D11Texture2D::from_raw(raw_tex));

            let need_recreate = match &self.interop {
                Some(b) => {
                    b.raw_device != d3d_ctx.device || b.width != width || b.height != height
                }
                None => true,
            };
            if need_recreate {
                self.interop = D3d11InteropBlitter::new(
                    &device,
                    &context,
                    d3d_ctx.device,
                    width,
                    height,
                );
            }
            let blitter = self.interop.as_mut()?;
            let lease = blitter.blit(&context, &src_texture, array_slice, matrix, range)?;
            self.hardware = true;
            Some(DecodedYuvFrame {
                data: Vec::new(),
                width,
                height,
                y_stride: width * 4,
                uv_stride: 0,
                format: YuvFormat::D3d11Rgba,
                uv_offset: 0,
                v_offset: 0,
                color_matrix: matrix,
                color_range: range,
                gpu_lease: Some(lease),
            })
        }
    }

    unsafe fn extract_yuv(
        &mut self,
        color_flags: u32,
        prefer_d3d11: bool,
    ) -> Result<DecodedYuvFrame, DecodeError> {
        unsafe {
            let raw_format = (*self.frame).format;
            if prefer_d3d11 && raw_format == ffi::AVPixelFormat::AV_PIX_FMT_D3D11 as c_int {
                let (matrix, range) = Self::resolve_color_info(&*self.frame, color_flags);
                if let Some(gpu_frame) = self.try_d3d11_zero_copy(matrix, range) {
                    return Ok(gpu_frame);
                }
            }

            let src_frame: &ffi::AVFrame = if is_hw_pix_fmt(raw_format) {
                ffi::av_frame_unref(self.sw_frame);
                let transferred = ffi::av_hwframe_transfer_data(self.sw_frame, self.frame, 0);
                if transferred < 0 {
                    return Err(DecodeError::Recoverable(format!(
                        "av_hwframe_transfer_data failed: {transferred}"
                    )));
                }
                // Preserve color metadata from the hardware frame if sw_frame cleared it.
                if (*self.sw_frame).colorspace == ffi::AVColorSpace::AVCOL_SPC_UNSPECIFIED {
                    (*self.sw_frame).colorspace = (*self.frame).colorspace;
                }
                if (*self.sw_frame).color_range == ffi::AVColorRange::AVCOL_RANGE_UNSPECIFIED {
                    (*self.sw_frame).color_range = (*self.frame).color_range;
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
                return Err(DecodeError::Recoverable("decoded frame has no size".into()));
            }
            let (color_matrix, color_range) = Self::resolve_color_info(src_frame, color_flags);
            let fmt = src_frame.format;

            if fmt == ffi::AVPixelFormat::AV_PIX_FMT_NV12 as c_int {
                return Self::pack_nv12(src_frame, width, height, color_matrix, color_range);
            }
            if fmt == ffi::AVPixelFormat::AV_PIX_FMT_P010LE as c_int {
                return Self::pack_p010(src_frame, width, height, color_matrix, color_range);
            }
            if fmt == ffi::AVPixelFormat::AV_PIX_FMT_YUV420P as c_int
                || fmt == ffi::AVPixelFormat::AV_PIX_FMT_YUVJ420P as c_int
            {
                return Self::pack_i420(src_frame, width, height, color_matrix, color_range);
            }
            if fmt == ffi::AVPixelFormat::AV_PIX_FMT_YUV444P as c_int
                || fmt == ffi::AVPixelFormat::AV_PIX_FMT_YUVJ444P as c_int
            {
                return Self::pack_yuv444(src_frame, width, height, color_matrix, color_range);
            }

            // Fallback for any other FFmpeg pixel format (e.g. YUV420P10LE, YUV422P, GBRP):
            // convert to NV12 with cached sws_scale instead of erroring out.
            self.convert_to_nv12_sws(src_frame, width, height, color_matrix, color_range)
        }
    }

    unsafe fn pack_nv12(
        src_frame: &ffi::AVFrame,
        width: usize,
        height: usize,
        color_matrix: ColorMatrix,
        color_range: ColorRange,
    ) -> Result<DecodedYuvFrame, DecodeError> {
        unsafe {
            let y_pitch = usize::try_from(src_frame.linesize[0]).unwrap_or(0);
            let uv_pitch = usize::try_from(src_frame.linesize[1]).unwrap_or(0);
            let y_src = src_frame.data[0];
            let uv_src = src_frame.data[1];
            let cw = width.div_ceil(2);
            let uv_row_bytes = cw * 2; // Always even so GL_RG8 never reads out of bounds!
            let uv_h = height.div_ceil(2);
            if y_src.is_null() || uv_src.is_null() || y_pitch < width || uv_pitch < width {
                return Err(DecodeError::Recoverable("invalid NV12 AVFrame planes".into()));
            }

            // Keep aligned stride for single-shot memcpy when padding is modest and even.
            let keep_y_stride = y_pitch >= width && y_pitch <= width + 512;
            let dst_y_stride = if keep_y_stride { y_pitch } else { width };
            let keep_uv_stride =
                uv_pitch >= uv_row_bytes && (uv_pitch % 2 == 0) && uv_pitch <= uv_row_bytes + 512;
            let dst_uv_stride = if keep_uv_stride { uv_pitch } else { uv_row_bytes };

            let y_bytes = dst_y_stride
                .checked_mul(height)
                .ok_or_else(|| DecodeError::Recoverable("NV12 Y plane overflows".into()))?;
            let uv_bytes = dst_uv_stride
                .checked_mul(uv_h)
                .ok_or_else(|| DecodeError::Recoverable("NV12 UV plane overflows".into()))?;
            let total = y_bytes
                .checked_add(uv_bytes)
                .ok_or_else(|| DecodeError::Recoverable("NV12 buffer overflows".into()))?;

            let mut data = acquire_frame_buffer(total);
            let dst_ptr = data.as_mut_ptr();
            if dst_y_stride == y_pitch {
                ptr::copy_nonoverlapping(y_src, dst_ptr, y_bytes);
            } else {
                for row in 0..height {
                    ptr::copy_nonoverlapping(
                        y_src.add(row * y_pitch),
                        dst_ptr.add(row * dst_y_stride),
                        width,
                    );
                }
            }
            let uv_dst = dst_ptr.add(y_bytes);
            if dst_uv_stride == uv_pitch {
                ptr::copy_nonoverlapping(uv_src, uv_dst, uv_bytes);
            } else {
                let copy_w = uv_row_bytes.min(uv_pitch);
                for row in 0..uv_h {
                    let row_dst = uv_dst.add(row * dst_uv_stride);
                    ptr::copy_nonoverlapping(uv_src.add(row * uv_pitch), row_dst, copy_w);
                    if copy_w < dst_uv_stride {
                        ptr::write_bytes(row_dst.add(copy_w), 128, dst_uv_stride - copy_w);
                    }
                }
            }
            data.set_len(total);
            Ok(DecodedYuvFrame {
                data,
                width: width as u32,
                height: height as u32,
                y_stride: dst_y_stride as u32,
                uv_stride: dst_uv_stride as u32,
                format: YuvFormat::Nv12,
                uv_offset: y_bytes as u32,
                v_offset: 0,
                color_matrix,
                color_range,
                gpu_lease: None,
            })
        }
    }

    unsafe fn pack_p010(
        src_frame: &ffi::AVFrame,
        width: usize,
        height: usize,
        color_matrix: ColorMatrix,
        color_range: ColorRange,
    ) -> Result<DecodedYuvFrame, DecodeError> {
        unsafe {
            let y_pitch = usize::try_from(src_frame.linesize[0]).unwrap_or(0);
            let uv_pitch = usize::try_from(src_frame.linesize[1]).unwrap_or(0);
            let y_src = src_frame.data[0];
            let uv_src = src_frame.data[1];
            let y_row_bytes = width * 2;
            let cw = width.div_ceil(2);
            let uv_row_bytes = cw * 4; // 2x u16 per chroma pixel (GL_RG16)
            let uv_h = height.div_ceil(2);
            if y_src.is_null()
                || uv_src.is_null()
                || y_pitch < y_row_bytes
                || uv_pitch < uv_row_bytes
            {
                return Err(DecodeError::Recoverable("invalid P010 AVFrame planes".into()));
            }
            let keep_y = (y_pitch % 2 == 0) && y_pitch <= y_row_bytes + 512;
            let dst_y_stride = if keep_y { y_pitch } else { y_row_bytes };
            let keep_uv = (uv_pitch % 4 == 0) && uv_pitch <= uv_row_bytes + 512;
            let dst_uv_stride = if keep_uv { uv_pitch } else { uv_row_bytes };
            let y_bytes = dst_y_stride
                .checked_mul(height)
                .ok_or_else(|| DecodeError::Recoverable("P010 Y overflows".into()))?;
            let uv_bytes = dst_uv_stride
                .checked_mul(uv_h)
                .ok_or_else(|| DecodeError::Recoverable("P010 UV overflows".into()))?;
            let total = y_bytes
                .checked_add(uv_bytes)
                .ok_or_else(|| DecodeError::Recoverable("P010 size overflows".into()))?;

            let mut data = acquire_frame_buffer(total);
            let dst_ptr = data.as_mut_ptr();
            if dst_y_stride == y_pitch {
                ptr::copy_nonoverlapping(y_src, dst_ptr, y_bytes);
            } else {
                for row in 0..height {
                    ptr::copy_nonoverlapping(
                        y_src.add(row * y_pitch),
                        dst_ptr.add(row * dst_y_stride),
                        y_row_bytes,
                    );
                }
            }
            let uv_dst = dst_ptr.add(y_bytes);
            if dst_uv_stride == uv_pitch {
                ptr::copy_nonoverlapping(uv_src, uv_dst, uv_bytes);
            } else {
                for row in 0..uv_h {
                    ptr::copy_nonoverlapping(
                        uv_src.add(row * uv_pitch),
                        uv_dst.add(row * dst_uv_stride),
                        uv_row_bytes,
                    );
                }
            }
            data.set_len(total);
            Ok(DecodedYuvFrame {
                data,
                width: width as u32,
                height: height as u32,
                y_stride: dst_y_stride as u32,
                uv_stride: dst_uv_stride as u32,
                format: YuvFormat::P010,
                uv_offset: y_bytes as u32,
                v_offset: 0,
                color_matrix,
                color_range,
                gpu_lease: None,
            })
        }
    }

    unsafe fn pack_i420(
        src_frame: &ffi::AVFrame,
        width: usize,
        height: usize,
        color_matrix: ColorMatrix,
        color_range: ColorRange,
    ) -> Result<DecodedYuvFrame, DecodeError> {
        unsafe {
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
                return Err(DecodeError::Recoverable("invalid YUV420P AVFrame planes".into()));
            }
            let keep_y = y_pitch <= width + 512;
            let dst_y_stride = if keep_y { y_pitch } else { width };
            let keep_uv = u_pitch == v_pitch && u_pitch <= cw + 512;
            let dst_uv_stride = if keep_uv { u_pitch } else { cw };

            let y_bytes = dst_y_stride
                .checked_mul(height)
                .ok_or_else(|| DecodeError::Recoverable("YUV420P Y overflows".into()))?;
            let c_bytes = dst_uv_stride
                .checked_mul(ch)
                .ok_or_else(|| DecodeError::Recoverable("YUV420P UV overflows".into()))?;
            let total = c_bytes
                .checked_mul(2)
                .and_then(|uv| y_bytes.checked_add(uv))
                .ok_or_else(|| DecodeError::Recoverable("YUV420P size overflows".into()))?;

            let mut data = acquire_frame_buffer(total);
            let dst_ptr = data.as_mut_ptr();
            if dst_y_stride == y_pitch {
                ptr::copy_nonoverlapping(src_frame.data[0], dst_ptr, y_bytes);
            } else {
                for row in 0..height {
                    ptr::copy_nonoverlapping(
                        src_frame.data[0].add(row * y_pitch),
                        dst_ptr.add(row * dst_y_stride),
                        width,
                    );
                }
            }
            let u_dst = dst_ptr.add(y_bytes);
            let v_dst = dst_ptr.add(y_bytes + c_bytes);
            if dst_uv_stride == u_pitch && dst_uv_stride == v_pitch {
                ptr::copy_nonoverlapping(src_frame.data[1], u_dst, c_bytes);
                ptr::copy_nonoverlapping(src_frame.data[2], v_dst, c_bytes);
            } else {
                for row in 0..ch {
                    ptr::copy_nonoverlapping(
                        src_frame.data[1].add(row * u_pitch),
                        u_dst.add(row * dst_uv_stride),
                        cw,
                    );
                    ptr::copy_nonoverlapping(
                        src_frame.data[2].add(row * v_pitch),
                        v_dst.add(row * dst_uv_stride),
                        cw,
                    );
                }
            }
            data.set_len(total);
            Ok(DecodedYuvFrame {
                data,
                width: width as u32,
                height: height as u32,
                y_stride: dst_y_stride as u32,
                uv_stride: dst_uv_stride as u32,
                format: YuvFormat::I420,
                uv_offset: y_bytes as u32,
                v_offset: (y_bytes + c_bytes) as u32,
                color_matrix,
                color_range,
                gpu_lease: None,
            })
        }
    }

    unsafe fn pack_yuv444(
        src_frame: &ffi::AVFrame,
        width: usize,
        height: usize,
        color_matrix: ColorMatrix,
        color_range: ColorRange,
    ) -> Result<DecodedYuvFrame, DecodeError> {
        unsafe {
            let y_pitch = usize::try_from(src_frame.linesize[0]).unwrap_or(0);
            let u_pitch = usize::try_from(src_frame.linesize[1]).unwrap_or(0);
            let v_pitch = usize::try_from(src_frame.linesize[2]).unwrap_or(0);
            if src_frame.data[0].is_null()
                || src_frame.data[1].is_null()
                || src_frame.data[2].is_null()
                || y_pitch < width
                || u_pitch < width
                || v_pitch < width
            {
                return Err(DecodeError::Recoverable("invalid YUV444P AVFrame planes".into()));
            }
            let keep_y = y_pitch <= width + 512;
            let dst_y_stride = if keep_y { y_pitch } else { width };
            let keep_uv = u_pitch == v_pitch && u_pitch <= width + 512;
            let dst_uv_stride = if keep_uv { u_pitch } else { width };

            let y_bytes = dst_y_stride
                .checked_mul(height)
                .ok_or_else(|| DecodeError::Recoverable("YUV444P Y overflows".into()))?;
            let c_bytes = dst_uv_stride
                .checked_mul(height)
                .ok_or_else(|| DecodeError::Recoverable("YUV444P UV overflows".into()))?;
            let total = c_bytes
                .checked_mul(2)
                .and_then(|uv| y_bytes.checked_add(uv))
                .ok_or_else(|| DecodeError::Recoverable("YUV444P size overflows".into()))?;

            let mut data = acquire_frame_buffer(total);
            let dst_ptr = data.as_mut_ptr();
            if dst_y_stride == y_pitch {
                ptr::copy_nonoverlapping(src_frame.data[0], dst_ptr, y_bytes);
            } else {
                for row in 0..height {
                    ptr::copy_nonoverlapping(
                        src_frame.data[0].add(row * y_pitch),
                        dst_ptr.add(row * dst_y_stride),
                        width,
                    );
                }
            }
            let u_dst = dst_ptr.add(y_bytes);
            let v_dst = dst_ptr.add(y_bytes + c_bytes);
            if dst_uv_stride == u_pitch && dst_uv_stride == v_pitch {
                ptr::copy_nonoverlapping(src_frame.data[1], u_dst, c_bytes);
                ptr::copy_nonoverlapping(src_frame.data[2], v_dst, c_bytes);
            } else {
                for row in 0..height {
                    ptr::copy_nonoverlapping(
                        src_frame.data[1].add(row * u_pitch),
                        u_dst.add(row * dst_uv_stride),
                        width,
                    );
                    ptr::copy_nonoverlapping(
                        src_frame.data[2].add(row * v_pitch),
                        v_dst.add(row * dst_uv_stride),
                        width,
                    );
                }
            }
            data.set_len(total);
            Ok(DecodedYuvFrame {
                data,
                width: width as u32,
                height: height as u32,
                y_stride: dst_y_stride as u32,
                uv_stride: dst_uv_stride as u32,
                format: YuvFormat::Yuv444,
                uv_offset: y_bytes as u32,
                v_offset: (y_bytes + c_bytes) as u32,
                color_matrix,
                color_range,
                gpu_lease: None,
            })
        }
    }

    unsafe fn convert_to_nv12_sws(
        &mut self,
        src_frame: &ffi::AVFrame,
        width: usize,
        height: usize,
        color_matrix: ColorMatrix,
        color_range: ColorRange,
    ) -> Result<DecodedYuvFrame, DecodeError> {
        unsafe {
            let src_fmt = pix_fmt_from_c_int(src_frame.format).ok_or_else(|| {
                DecodeError::Recoverable(format!(
                    "unsupported YUV pixel format {}",
                    src_frame.format
                ))
            })?;
            let dst_fmt = ffi::AVPixelFormat::AV_PIX_FMT_NV12;
            let key = (width as i32, height as i32, src_frame.format, dst_fmt as i32);
            if self.sws_key != Some(key) {
                if !self.sws.is_null() {
                    ffi::sws_freeContext(self.sws);
                    self.sws = ptr::null_mut();
                }
                self.sws = ffi::sws_getContext(
                    width as c_int,
                    height as c_int,
                    src_fmt,
                    width as c_int,
                    height as c_int,
                    dst_fmt,
                    SWS_BILINEAR_FLAG,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null(),
                );
                self.sws_key = Some(key);
            }
            if self.sws.is_null() {
                return Err(DecodeError::Recoverable(format!(
                    "sws_getContext failed for pixel format {}",
                    src_frame.format
                )));
            }
            let uv_stride = width.div_ceil(2) * 2;
            let uv_h = height.div_ceil(2);
            let y_bytes = width * height;
            let uv_bytes = uv_stride * uv_h;
            let total = y_bytes + uv_bytes;
            let mut data = acquire_frame_buffer(total);
            let dst_ptr = data.as_mut_ptr();
            let mut dst_data: [*mut u8; 4] = [
                dst_ptr,
                dst_ptr.add(y_bytes),
                ptr::null_mut(),
                ptr::null_mut(),
            ];
            let mut dst_linesize: [c_int; 4] = [width as c_int, uv_stride as c_int, 0, 0];
            let scaled = ffi::sws_scale(
                self.sws,
                src_frame.data.as_ptr() as *const *const u8,
                src_frame.linesize.as_ptr(),
                0,
                height as c_int,
                dst_data.as_mut_ptr(),
                dst_linesize.as_mut_ptr(),
            );
            if scaled <= 0 {
                return Err(DecodeError::Recoverable("sws_scale to NV12 failed".into()));
            }
            data.set_len(total);
            Ok(DecodedYuvFrame {
                data,
                width: width as u32,
                height: height as u32,
                y_stride: width as u32,
                uv_stride: uv_stride as u32,
                format: YuvFormat::Nv12,
                uv_offset: y_bytes as u32,
                v_offset: 0,
                color_matrix,
                color_range,
                gpu_lease: None,
            })
        }
    }

    pub fn decode(&mut self, annex_b: &[u8]) -> Result<Option<DecodedFrame>, DecodeError> {
        self.decode_ex(annex_b, CodecHint::Auto)
    }

    pub fn decode_ex(
        &mut self,
        annex_b: &[u8],
        codec_hint: CodecHint,
    ) -> Result<Option<DecodedFrame>, DecodeError> {
        if annex_b.is_empty() || annex_b.len() > i32::MAX as usize {
            return Err(DecodeError::InvalidInput(
                "invalid Annex-B packet length".into(),
            ));
        }
        self.ensure_codec(annex_b, codec_hint)?;
        unsafe {
            if !self.send_and_drain(annex_b)? {
                return Ok(None);
            }
            // Only convert the latest decoded frame.
            self.convert().map(Some)
        }
    }

    unsafe fn convert(&mut self) -> Result<DecodedFrame, DecodeError> {
        unsafe {
            let format = (*self.frame).format;
            if is_hw_pix_fmt(format) {
                ffi::av_frame_unref(self.sw_frame);
                let transferred = ffi::av_hwframe_transfer_data(self.sw_frame, self.frame, 0);
                if transferred < 0 {
                    return Err(DecodeError::Recoverable(format!(
                        "av_hwframe_transfer_data failed: {transferred}"
                    )));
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

    /// Prefers FFmpeg's SIMD `sws_scale`; falls back to a multi-band scalar
    /// converter only if swscale rejects the source pixel format.
    unsafe fn convert_swscale(&mut self, frame: &ffi::AVFrame) -> Result<DecodedFrame, DecodeError> {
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
            return Err(DecodeError::Recoverable("decoded frame has no size".into()));
        }
        if let Some(frame) = unsafe { self.convert_small_sws(frame)? } {
            return Ok(frame);
        }

        let format = frame.format;
        let nv12 = format == ffi::AVPixelFormat::AV_PIX_FMT_NV12 as i32;
        let planar = format == ffi::AVPixelFormat::AV_PIX_FMT_YUV420P as i32
            || format == ffi::AVPixelFormat::AV_PIX_FMT_YUVJ420P as i32;
        if !nv12 && !planar {
            return Err(DecodeError::Recoverable(format!(
                "unsupported decoded pixel format {format}"
            )));
        }
        let stride = width * 4;
        let total = stride * height;
        let mut rgba = acquire_frame_buffer(total);
        rgba.resize(total, 255);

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
                            (
                                &u_slice[(row / 2) * u_stride..],
                                &v_slice[(row / 2) * v_stride..],
                            )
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
                            let (r, g, b) = yuv_to_rgb(yy, u, v);
                            let i = col * 4;
                            out_row[i] = r;
                            out_row[i + 1] = g;
                            out_row[i + 2] = b;
                            out_row[i + 3] = 255;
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

    unsafe fn convert_small_sws(
        &mut self,
        frame: &ffi::AVFrame,
    ) -> Result<Option<DecodedFrame>, DecodeError> {
        unsafe {
            let (width, height) = (frame.width.max(0), frame.height.max(0));
            if width == 0 || height == 0 {
                return Err(DecodeError::Recoverable("decoded frame has no size".into()));
            }
            let Some(src_fmt) = pix_fmt_from_c_int(frame.format) else {
                return Ok(None);
            };
            let dst_fmt = ffi::AVPixelFormat::AV_PIX_FMT_RGBA;
            let key = (width, height, frame.format, dst_fmt as i32);
            if self.sws_key != Some(key) {
                if !self.sws.is_null() {
                    ffi::sws_freeContext(self.sws);
                    self.sws = ptr::null_mut();
                }
                self.sws = ffi::sws_getContext(
                    width,
                    height,
                    src_fmt,
                    width,
                    height,
                    dst_fmt,
                    SWS_BILINEAR_FLAG,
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
            let total = stride * height as usize;
            let mut rgba = acquire_frame_buffer(total);
            let mut dst_data: [*mut u8; 4] = [
                rgba.as_mut_ptr(),
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
            ];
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
            // SAFETY: `sws_scale` wrote all `height` rows of `stride` bytes.
            rgba.set_len(total);
            Ok(Some(DecodedFrame {
                rgba,
                width: width as u32,
                height: height as u32,
                stride: stride as u32,
            }))
        }
    }

    fn convert_software(frame: &ffi::AVFrame) -> Result<DecodedFrame, DecodeError> {
        let width = frame.width.max(0) as usize;
        let height = frame.height.max(0) as usize;
        if width == 0 || height == 0 {
            return Err(DecodeError::Recoverable("decoded frame has no size".into()));
        }
        let format = frame.format;
        let total = width * height * 4;
        let mut rgba = acquire_frame_buffer(total);
        rgba.resize(total, 255);
        if format == ffi::AVPixelFormat::AV_PIX_FMT_NV12 as c_int {
            let y_pitch = frame.linesize[0] as usize;
            let uv_pitch = frame.linesize[1] as usize;
            let y_plane = unsafe { std::slice::from_raw_parts(frame.data[0], y_pitch * height) };
            let uv_plane = unsafe {
                std::slice::from_raw_parts(frame.data[1], uv_pitch * height.div_ceil(2))
            };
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
                    rgba[i + 3] = 255;
                }
            }
        } else if format == ffi::AVPixelFormat::AV_PIX_FMT_YUV420P as c_int
            || format == ffi::AVPixelFormat::AV_PIX_FMT_YUVJ420P as c_int
        {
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
                    rgba[i + 3] = 255;
                }
            }
        } else {
            return Err(DecodeError::Recoverable(format!(
                "unsupported decoded pixel format {format}"
            )));
        }
        Ok(DecodedFrame {
            rgba,
            width: width as u32,
            height: height as u32,
            stride: (width * 4) as u32,
        })
    }
}

/// Legacy Annex-B parameter-set sniffer used ONLY when `CODEC_ID == 0`.
///
/// Key disambiguation rules:
/// - H.264 SPS (`nal_type == 7`) always has `nal_ref_idc != 0` and bit 0 == 1
///   (`0x27`/`0x47`/`0x67`), which is impossible for layer-0 HEVC NAL headers
///   (whose bit 0 is `nuh_layer_id[5] == 0`).
/// - H.264 PPS (`nal_type == 8`) MUST have `nal_ref_idc != 0` (rejects HEVC
///   `TSA_N` = `0x08`). Furthermore, `0x28` collides with HEVC `IDR_N_LP` (type
///   20) and `0x48` collides with HEVC `EOS_NUT` (type 36): when `byte1` has a
///   valid layer-0 HEVC second header byte (`(byte1 & 0xf8) == 0 && (byte1 & 0x07) >= 1`),
///   `0x28`/`0x48` are NOT treated as H.264 PPS!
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
                let forbidden_zero = (byte0 & 0x80) == 0;
                let nal_ref_idc = (byte0 >> 5) & 0x03;
                let h264_type = byte0 & 0x1f;
                let byte1_opt = annex_b.get(header + 1).copied();
                let valid_hevc_b1 =
                    byte1_opt.is_some_and(|b1| (b1 & 0xf8) == 0 && (b1 & 0x07) >= 1);

                // H.264 SPS: forbidden=0, nal_ref_idc!=0, type=7 (odd byte -> never layer-0 HEVC).
                if forbidden_zero && nal_ref_idc != 0 && h264_type == 7 {
                    return Some(false);
                }
                // H.264 PPS: forbidden=0, nal_ref_idc!=0, type=8.
                // Guard against HEVC IDR_N_LP (0x28) and EOS_NUT (0x48) which carry valid HEVC byte1.
                if forbidden_zero && nal_ref_idc != 0 && h264_type == 8 {
                    let collides_with_hevc = matches!(byte0, 0x28 | 0x48) && valid_hevc_b1;
                    if !collides_with_hevc {
                        return Some(false);
                    }
                }

                if let Some(byte1) = byte1_opt {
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

fn yuv_to_rgb(yy: i32, u: i32, v: i32) -> (u8, u8, u8) {
    let c = (yy.max(0) * 298 + 128) >> 8;
    let r = (c + ((409 * v) >> 8)).clamp(0, 255) as u8;
    let g = (c - ((100 * u + 208 * v) >> 8)).clamp(0, 255) as u8;
    let b = (c + ((516 * u) >> 8)).clamp(0, 255) as u8;
    (r, g, b)
}

impl Drop for FfmpegDecoder {
    fn drop(&mut self) {
        self.reset_codec();
    }
}

#[allow(dead_code)]
const _: Option<*const c_char> = None;

#[cfg(test)]
mod tests {
    use super::detect_codec_from_params;

    #[test]
    fn detect_codec_ignores_h264_slices_including_amf_0x41_p_frames() {
        let amf_p_frame = [0, 0, 0, 1, 0x41, 0x9a, 0x24, 0x6c, 0x41, 0x01];
        assert_eq!(detect_codec_from_params(&amf_p_frame), None);

        let amf_p_frame_with_01 = [0, 0, 0, 1, 0x41, 0x01, 0, 0, 0, 1, 0x43, 0x01];
        assert_eq!(detect_codec_from_params(&amf_p_frame_with_01), None);

        let h264_idr_45 = [0, 0, 0, 1, 0x45, 0x88, 0x84, 0x21];
        assert_eq!(detect_codec_from_params(&h264_idr_45), None);
        let h264_idr_65 = [0, 0, 1, 0x65, 0x88, 0x84, 0x21];
        assert_eq!(detect_codec_from_params(&h264_idr_65), None);
    }

    #[test]
    fn detect_codec_does_not_misidentify_hevc_idr_n_lp_tsa_n_or_eos_as_h264() {
        // HEVC IDR_N_LP (nal_type=20 -> byte0=0x28, byte1=0x01)
        let hevc_idr_n_lp = [0, 0, 0, 1, 0x28, 0x01, 0xaf, 0x08, 0x10];
        assert_eq!(detect_codec_from_params(&hevc_idr_n_lp), None);

        // HEVC TSA_N (nal_type=4 -> byte0=0x08, byte1=0x01)
        let hevc_tsa_n = [0, 0, 0, 1, 0x08, 0x01, 0x20, 0x10];
        assert_eq!(detect_codec_from_params(&hevc_tsa_n), None);

        // HEVC EOS_NUT (nal_type=36 -> byte0=0x48, byte1=0x01)
        let hevc_eos = [0, 0, 0, 1, 0x48, 0x01];
        assert_eq!(detect_codec_from_params(&hevc_eos), None);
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

        // nal_ref_idc == 0 is invalid for H.264 SPS/PPS.
        let zero_ref_sps = [0, 0, 0, 1, 0x07, 0x42, 0x00, 0x1e];
        assert_eq!(detect_codec_from_params(&zero_ref_sps), None);
    }

    #[test]
    fn detect_codec_identifies_valid_hevc_param_sets() {
        let hevc_vps_sps_pps = [
            0, 0, 0, 1, 0x40, 0x01, 0x0c, 0x01, // VPS
            0, 0, 0, 1, 0x42, 0x01, 0x01, 0x01, // SPS
            0, 0, 0, 1, 0x44, 0x01, 0xc1, 0x72, // PPS
        ];
        assert_eq!(detect_codec_from_params(&hevc_vps_sps_pps), Some(true));

        let hevc_sps_pps = [
            0, 0, 1, 0x42, 0x01, 0x01, // SPS
            0, 0, 1, 0x44, 0x01, 0xc1, // PPS
        ];
        assert_eq!(detect_codec_from_params(&hevc_sps_pps), Some(true));

        let single_hevc_vps = [0, 0, 0, 1, 0x40, 0x01, 0x0c, 0x01];
        assert_eq!(detect_codec_from_params(&single_hevc_vps), None);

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
