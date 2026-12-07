use std::fmt;
use std::time::{Duration, Instant};

use ::windows::Win32::Foundation::{E_ACCESSDENIED, POINT, RECT};
use ::windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use ::windows::Win32::Graphics::Direct3D11::{
    D3D11_BIND_RENDER_TARGET, D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
    D3D11_CREATE_DEVICE_VIDEO_SUPPORT, D3D11_MAP_READ, D3D11_MAPPED_SUBRESOURCE,
    D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC, D3D11_USAGE_DEFAULT, D3D11_USAGE_STAGING,
    D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE, D3D11_VIDEO_PROCESSOR_CONTENT_DESC,
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC, D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC_0,
    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC, D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC_0,
    D3D11_VIDEO_PROCESSOR_STREAM, D3D11_VIDEO_USAGE_PLAYBACK_NORMAL,
    D3D11_VPIV_DIMENSION_TEXTURE2D, D3D11_VPOV_DIMENSION_TEXTURE2D, D3D11CreateDevice,
    ID3D11Device, ID3D11DeviceContext, ID3D11Texture2D, ID3D11VideoContext, ID3D11VideoDevice,
    ID3D11VideoProcessor, ID3D11VideoProcessorEnumerator, ID3D11VideoProcessorOutputView,
};
use ::windows::Win32::Graphics::Dxgi::Common::{
    DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_FORMAT_NV12, DXGI_MODE_ROTATION,
    DXGI_MODE_ROTATION_IDENTITY, DXGI_MODE_ROTATION_ROTATE90, DXGI_MODE_ROTATION_ROTATE180,
    DXGI_MODE_ROTATION_ROTATE270, DXGI_MODE_ROTATION_UNSPECIFIED, DXGI_RATIONAL, DXGI_SAMPLE_DESC,
};
use ::windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory1, DXGI_ERROR_ACCESS_DENIED, DXGI_ERROR_ACCESS_LOST,
    DXGI_ERROR_NOT_CURRENTLY_AVAILABLE, DXGI_ERROR_NOT_FOUND, DXGI_ERROR_SESSION_DISCONNECTED,
    DXGI_ERROR_UNSUPPORTED, DXGI_ERROR_WAIT_TIMEOUT, DXGI_OUTDUPL_FRAME_INFO, IDXGIFactory1,
    IDXGIOutput1, IDXGIOutputDuplication,
};
use ::windows::Win32::Graphics::Gdi::{MONITOR_DEFAULTTOPRIMARY, MonitorFromPoint};
use ::windows::core::{Error as WinError, Interface, Result as WinResult};

use crate::convert::bgra_to_nv12_scaled;
use crate::frame::{Frame, FrameData};

#[derive(Clone, Debug)]
pub struct MonitorInfo {
    pub index: u8,
    pub name: String,
    pub width: u32,
    pub height: u32,
    pub primary: bool,
}

/// Enumerates attached desktop monitors, with the primary monitor first (index 0).
pub fn list_monitors() -> Vec<MonitorInfo> {
    let primary = unsafe { MonitorFromPoint(POINT { x: 0, y: 0 }, MONITOR_DEFAULTTOPRIMARY) };
    let Ok(factory) = (unsafe { CreateDXGIFactory1::<IDXGIFactory1>() }) else {
        return Vec::new();
    };
    let mut entries: Vec<(bool, String, u32, u32)> = Vec::new();
    for adapter_index in 0.. {
        let Ok(adapter) = (unsafe { factory.EnumAdapters1(adapter_index) }) else {
            break;
        };
        for output_index in 0.. {
            let Ok(output) = (unsafe { adapter.EnumOutputs(output_index) }) else {
                break;
            };
            let Ok(desc) = (unsafe { output.GetDesc() }) else {
                continue;
            };
            if !desc.AttachedToDesktop.as_bool() {
                continue;
            }
            let rect = desc.DesktopCoordinates;
            let width = (rect.right - rect.left).max(0) as u32;
            let height = (rect.bottom - rect.top).max(0) as u32;
            let end = desc
                .DeviceName
                .iter()
                .position(|&c| c == 0)
                .unwrap_or(desc.DeviceName.len());
            let name = String::from_utf16_lossy(&desc.DeviceName[..end]);
            let is_primary = !primary.is_invalid() && desc.Monitor == primary;
            entries.push((is_primary, name, width, height));
        }
    }
    // Primary monitor always comes first as index 0.
    entries.sort_by_key(|(is_primary, _, _, _)| u8::from(!*is_primary));
    entries
        .into_iter()
        .enumerate()
        .take(16)
        .map(|(i, (primary, name, width, height))| MonitorInfo {
            index: i as u8,
            name,
            width,
            height,
            primary,
        })
        .collect()
}

#[derive(Debug)]
pub struct CaptureError {
    operation: &'static str,
    source: Option<WinError>,
}

impl CaptureError {
    fn message(operation: &'static str) -> Self {
        Self {
            operation,
            source: None,
        }
    }

    fn from_win(operation: &'static str, source: WinError) -> Self {
        Self {
            operation,
            source: Some(source),
        }
    }

    fn is_access_lost(&self) -> bool {
        self.source
            .as_ref()
            .is_some_and(|error| error.code() == DXGI_ERROR_ACCESS_LOST)
    }
}

impl fmt::Display for CaptureError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.operation)?;
        if let Some(error) = &self.source {
            write!(f, ": {error}")?;
            match error.code() {
                E_ACCESSDENIED
                | DXGI_ERROR_ACCESS_DENIED
                | DXGI_ERROR_ACCESS_LOST
                | DXGI_ERROR_SESSION_DISCONNECTED => {
                    f.write_str(
                        " (unlock Windows and run in an active interactive desktop session)",
                    )?;
                }
                DXGI_ERROR_UNSUPPORTED => {
                    f.write_str(" (desktop mode does not support DXGI Desktop Duplication)")?
                }
                DXGI_ERROR_NOT_CURRENTLY_AVAILABLE => f.write_str(
                    " (desktop duplication is unavailable or the session limit was reached)",
                )?,
                _ => {}
            }
        }
        Ok(())
    }
}

impl std::error::Error for CaptureError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        self.source.as_ref().map(|error| error as _)
    }
}

type Result<T> = std::result::Result<T, CaptureError>;

trait WinContext<T> {
    fn at(self, operation: &'static str) -> Result<T>;
}

impl<T> WinContext<T> for WinResult<T> {
    fn at(self, operation: &'static str) -> Result<T> {
        self.map_err(|error| CaptureError::from_win(operation, error))
    }
}

/// DXGI Desktop Duplication for a selected monitor (default: primary, 0).
pub struct DesktopCapture {
    pipeline: Option<Pipeline>,
    screen: u8,
    start: Instant,
    next_seq: u64,
}

impl DesktopCapture {
    pub fn new() -> Result<Self> {
        Self::new_for_screen(0)
    }

    pub fn new_for_screen(screen: u8) -> Result<Self> {
        Ok(Self {
            pipeline: Some(Pipeline::open(screen)?),
            screen,
            start: Instant::now(),
            next_seq: 0,
        })
    }

    pub fn screen(&self) -> u8 {
        self.screen
    }

    pub fn switch_screen(&mut self, screen: u8) -> Result<()> {
        if self.screen == screen && self.pipeline.is_some() {
            return Ok(());
        }
        self.pipeline = Some(Pipeline::open(screen)?);
        self.screen = screen;
        Ok(())
    }

    /// Returns `None` on a DXGI wait timeout. Re-enumerates the output once
    /// when desktop duplication is lost, keeping the sequence and timebase.
    pub fn next_frame(&mut self, timeout: Duration) -> Result<Option<Frame>> {
        self.next_inner(timeout, None)
    }

    /// Captures and converts directly to NV12 at `(max_width, max_height)` cap
    /// using the GPU D3D11 VideoProcessor when available (5x less PCIe readback
    /// and zero CPU scaling/color conversion), falling back to parallel CPU NV12.
    pub fn next_nv12_frame(
        &mut self,
        timeout: Duration,
        max_width: u32,
        max_height: u32,
    ) -> Result<Option<Frame>> {
        self.next_inner(timeout, Some((max_width, max_height)))
    }

    fn next_inner(
        &mut self,
        timeout: Duration,
        nv12_cap: Option<(u32, u32)>,
    ) -> Result<Option<Frame>> {
        let started = Instant::now();
        for attempt in 0..=1 {
            if self.pipeline.is_none() {
                self.pipeline = Some(Pipeline::open(self.screen)?);
            }
            // UINT_MAX is INFINITE in DXGI. Keep all waits bounded.
            let wait_ms = timeout
                .saturating_sub(started.elapsed())
                .as_nanos()
                .div_ceil(1_000_000)
                .min(u128::from(u32::MAX - 1)) as u32;
            let result = self.pipeline.as_mut().unwrap().grab(
                wait_ms,
                self.start,
                self.next_seq,
                self.screen,
                nv12_cap,
            );
            match result {
                Err(error) if error.is_access_lost() => {
                    self.pipeline = None;
                    if attempt == 1 {
                        return Err(error);
                    }
                }
                result => {
                    if matches!(result, Ok(Some(_))) {
                        self.next_seq += 1;
                    }
                    return result;
                }
            }
        }
        unreachable!()
    }
}

struct GpuNv12Converter {
    video_device: ID3D11VideoDevice,
    video_context: ID3D11VideoContext,
    enumerator: ID3D11VideoProcessorEnumerator,
    processor: ID3D11VideoProcessor,
    nv12_gpu: ID3D11Texture2D,
    nv12_staging: ID3D11Texture2D,
    output_view: ID3D11VideoProcessorOutputView,
    src_size: (u32, u32),
    dst_size: (u32, u32),
}

impl GpuNv12Converter {
    fn create(
        device: &ID3D11Device,
        context: &ID3D11DeviceContext,
        src_w: u32,
        src_h: u32,
        dst_w: u32,
        dst_h: u32,
    ) -> Option<Self> {
        let video_device: ID3D11VideoDevice = device.cast().ok()?;
        let video_context: ID3D11VideoContext = context.cast().ok()?;
        let content_desc = D3D11_VIDEO_PROCESSOR_CONTENT_DESC {
            InputFrameFormat: D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE,
            InputFrameRate: DXGI_RATIONAL {
                Numerator: 60,
                Denominator: 1,
            },
            InputWidth: src_w,
            InputHeight: src_h,
            OutputFrameRate: DXGI_RATIONAL {
                Numerator: 60,
                Denominator: 1,
            },
            OutputWidth: dst_w,
            OutputHeight: dst_h,
            Usage: D3D11_VIDEO_USAGE_PLAYBACK_NORMAL,
        };
        let enumerator =
            unsafe { video_device.CreateVideoProcessorEnumerator(&content_desc) }.ok()?;
        let processor = unsafe { video_device.CreateVideoProcessor(&enumerator, 0) }.ok()?;

        let gpu_desc = D3D11_TEXTURE2D_DESC {
            Width: dst_w,
            Height: dst_h,
            MipLevels: 1,
            ArraySize: 1,
            Format: DXGI_FORMAT_NV12,
            SampleDesc: DXGI_SAMPLE_DESC {
                Count: 1,
                Quality: 0,
            },
            Usage: D3D11_USAGE_DEFAULT,
            BindFlags: D3D11_BIND_RENDER_TARGET.0 as u32,
            CPUAccessFlags: 0,
            MiscFlags: 0,
        };
        let mut nv12_gpu = None;
        unsafe { device.CreateTexture2D(&gpu_desc, None, Some(&mut nv12_gpu)) }.ok()?;
        let nv12_gpu = nv12_gpu?;

        let staging_desc = D3D11_TEXTURE2D_DESC {
            Usage: D3D11_USAGE_STAGING,
            BindFlags: 0,
            CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
            ..gpu_desc
        };
        let mut nv12_staging = None;
        unsafe { device.CreateTexture2D(&staging_desc, None, Some(&mut nv12_staging)) }.ok()?;
        let nv12_staging = nv12_staging?;

        let out_desc = D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC {
            ViewDimension: D3D11_VPOV_DIMENSION_TEXTURE2D,
            Anonymous: D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC_0 {
                Texture2D: ::windows::Win32::Graphics::Direct3D11::D3D11_TEX2D_VPOV { MipSlice: 0 },
            },
        };
        let mut output_view = None;
        unsafe {
            video_device.CreateVideoProcessorOutputView(
                &nv12_gpu,
                &enumerator,
                &out_desc,
                Some(&mut output_view),
            )
        }
        .ok()?;
        let output_view = output_view?;

        let src_rect = RECT {
            left: 0,
            top: 0,
            right: src_w as i32,
            bottom: src_h as i32,
        };
        let dst_rect = RECT {
            left: 0,
            top: 0,
            right: dst_w as i32,
            bottom: dst_h as i32,
        };
        unsafe {
            video_context.VideoProcessorSetStreamSourceRect(&processor, 0, true, Some(&src_rect));
            video_context.VideoProcessorSetStreamDestRect(&processor, 0, true, Some(&dst_rect));
            video_context.VideoProcessorSetOutputTargetRect(&processor, true, Some(&dst_rect));
        }

        Some(Self {
            video_device,
            video_context,
            enumerator,
            processor,
            nv12_gpu,
            nv12_staging,
            output_view,
            src_size: (src_w, src_h),
            dst_size: (dst_w, dst_h),
        })
    }

    fn convert(
        &self,
        context: &ID3D11DeviceContext,
        src_texture: &ID3D11Texture2D,
        screen: u8,
        pts_us: u64,
        seq: u64,
    ) -> Option<Frame> {
        let in_desc = D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC {
            FourCC: 0,
            ViewDimension: D3D11_VPIV_DIMENSION_TEXTURE2D,
            Anonymous: D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC_0 {
                Texture2D: ::windows::Win32::Graphics::Direct3D11::D3D11_TEX2D_VPIV {
                    MipSlice: 0,
                    ArraySlice: 0,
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

        let mut stream = D3D11_VIDEO_PROCESSOR_STREAM {
            Enable: true.into(),
            pInputSurface: std::mem::ManuallyDrop::new(Some(input_view)),
            ..Default::default()
        };
        let blt_res = unsafe {
            self.video_context.VideoProcessorBlt(
                &self.processor,
                &self.output_view,
                0,
                std::slice::from_ref(&stream),
            )
        };
        // CRITICAL: release the VideoProcessorInputView (and its COM reference
        // to the DXGI desktop texture) BEFORE ReleaseFrame() is called!
        unsafe {
            std::mem::ManuallyDrop::drop(&mut stream.pInputSurface);
        }
        if blt_res.is_err() {
            return None;
        }

        let (dst_w, dst_h) = (self.dst_size.0 as usize, self.dst_size.1 as usize);
        let mut map = D3D11_MAPPED_SUBRESOURCE::default();
        unsafe {
            context.CopyResource(&self.nv12_staging, &self.nv12_gpu);
            context
                .Map(&self.nv12_staging, 0, D3D11_MAP_READ, 0, Some(&mut map))
                .ok()?;
        }
        let _mapped = MappedTexture {
            context,
            texture: &self.nv12_staging,
        };
        let pitch = map.RowPitch as usize;
        if map.pData.is_null() || pitch < dst_w {
            return None;
        }
        let uv_rows = dst_h / 2;
        let total_rows = dst_h + uv_rows;
        let bytes = pitch.checked_mul(total_rows)?;
        let raw = unsafe { std::slice::from_raw_parts(map.pData.cast::<u8>(), bytes) };
        let (y, uv) = copy_nv12_planes(raw, pitch, dst_w, dst_h)?;

        Some(Frame {
            width: self.dst_size.0,
            height: self.dst_size.1,
            screen,
            pts_us,
            seq,
            data: FrameData::Nv12 {
                y_stride: dst_w,
                uv_stride: dst_w,
                y,
                uv,
            },
        })
    }
}

struct Pipeline {
    duplication: IDXGIOutputDuplication,
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    staging: Option<(u32, u32, ID3D11Texture2D)>,
    gpu_nv12: Option<GpuNv12Converter>,
    gpu_nv12_disabled: bool,
    rotation: DXGI_MODE_ROTATION,
}

impl Pipeline {
    fn open(screen: u8) -> Result<Self> {
        let primary = unsafe { MonitorFromPoint(POINT { x: 0, y: 0 }, MONITOR_DEFAULTTOPRIMARY) };
        if primary.is_invalid() {
            return Err(CaptureError::message(
                "no primary monitor on this desktop; sign in and unlock Windows",
            ));
        }
        let factory: IDXGIFactory1 = unsafe { CreateDXGIFactory1() }.at("CreateDXGIFactory1")?;
        let mut candidates = Vec::new();
        for adapter_index in 0.. {
            let adapter = match unsafe { factory.EnumAdapters1(adapter_index) } {
                Err(error) if error.code() == DXGI_ERROR_NOT_FOUND => break,
                result => result.at("EnumAdapters1")?,
            };
            for output_index in 0.. {
                let output = match unsafe { adapter.EnumOutputs(output_index) } {
                    Err(error) if error.code() == DXGI_ERROR_NOT_FOUND => break,
                    result => result.at("EnumOutputs")?,
                };
                let desc = unsafe { output.GetDesc() }.at("IDXGIOutput::GetDesc")?;
                if !desc.AttachedToDesktop.as_bool() {
                    continue;
                }
                let is_primary = desc.Monitor == primary;
                candidates.push((is_primary, adapter.clone(), output));
            }
        }
        candidates.sort_by_key(|(is_primary, _, _)| u8::from(!*is_primary));
        if candidates.is_empty() {
            return Err(CaptureError::message(
                "no DXGI output found; sign in to an interactive Windows desktop",
            ));
        }
        let target_idx = (screen as usize).min(candidates.len() - 1);
        let (_, adapter, output) = &candidates[target_idx];
        let output: IDXGIOutput1 = output.cast().at("query IDXGIOutput1")?;
        let (mut device, mut context) = (None, None);
        // Request VIDEO_SUPPORT first for hardware VideoProcessor BGRA->NV12;
        // fall back to BGRA_SUPPORT alone if the adapter refuses video support.
        let created = unsafe {
            D3D11CreateDevice(
                adapter,
                D3D_DRIVER_TYPE_UNKNOWN,
                Default::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut context),
            )
        };
        if created.is_err() {
            device = None;
            context = None;
            unsafe {
                D3D11CreateDevice(
                    adapter,
                    D3D_DRIVER_TYPE_UNKNOWN,
                    Default::default(),
                    D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                    None,
                    D3D11_SDK_VERSION,
                    Some(&mut device),
                    None,
                    Some(&mut context),
                )
            }
            .at("D3D11CreateDevice")?;
        }
        let device = device.ok_or_else(|| CaptureError::message("D3D11 returned no device"))?;
        let context =
            context.ok_or_else(|| CaptureError::message("D3D11 returned no immediate context"))?;
        let duplication =
            unsafe { output.DuplicateOutput(&device) }.at("DuplicateOutput for monitor")?;
        let rotation = unsafe { duplication.GetDesc() }.Rotation;
        Ok(Self {
            duplication,
            device,
            context,
            staging: None,
            gpu_nv12: None,
            gpu_nv12_disabled: false,
            rotation,
        })
    }

    fn grab(
        &mut self,
        wait_ms: u32,
        start: Instant,
        seq: u64,
        screen: u8,
        nv12_cap: Option<(u32, u32)>,
    ) -> Result<Option<Frame>> {
        let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
        let mut resource = None;
        match unsafe {
            self.duplication
                .AcquireNextFrame(wait_ms, &mut info, &mut resource)
        } {
            Err(error) if error.code() == DXGI_ERROR_WAIT_TIMEOUT => return Ok(None),
            result => result.at("AcquireNextFrame")?,
        }
        let acquired = AcquiredFrame(Some(self.duplication.clone()));
        // After the initial frame, ignore empty wakeups with neither desktop
        // presentation nor cursor movement.
        if seq > 0
            && info.LastPresentTime == 0
            && info.LastMouseUpdateTime == 0
            && info.AccumulatedFrames == 0
        {
            acquired.release().at("ReleaseFrame")?;
            return Ok(None);
        }
        let pts_us = start.elapsed().as_micros() as u64;
        let copied = (|| {
            let resource = resource
                .ok_or_else(|| CaptureError::message("DXGI returned no desktop resource"))?;
            let texture = resource
                .cast::<ID3D11Texture2D>()
                .at("query desktop texture")?;
            if let Some((max_w, max_h)) = nv12_cap {
                self.copy_texture_nv12(&texture, screen, pts_us, seq, max_w, max_h)
            } else {
                self.copy_texture(&texture, screen, pts_us, seq)
            }
        })();
        // Unmap and drop the acquired texture before releasing the desktop frame,
        // including when copying failed. ACCESS_LOST takes precedence on release.
        acquired.release().at("ReleaseFrame")?;
        copied.map(Some)
    }

    fn copy_texture_nv12(
        &mut self,
        texture: &ID3D11Texture2D,
        screen: u8,
        pts_us: u64,
        seq: u64,
        max_w: u32,
        max_h: u32,
    ) -> Result<Frame> {
        let mut desc = D3D11_TEXTURE2D_DESC::default();
        unsafe { texture.GetDesc(&mut desc) };
        if desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM || desc.Width == 0 || desc.Height == 0 {
            return Err(CaptureError::message(
                "expected a nonempty BGRA8 desktop texture",
            ));
        }
        let unrotated = matches!(
            self.rotation,
            DXGI_MODE_ROTATION_UNSPECIFIED | DXGI_MODE_ROTATION_IDENTITY
        );
        if unrotated && !self.gpu_nv12_disabled {
            let (dst_w, dst_h) = fit_even_size(desc.Width, desc.Height, max_w, max_h);
            let need_rebuild = self.gpu_nv12.as_ref().is_none_or(|c| {
                c.src_size != (desc.Width, desc.Height) || c.dst_size != (dst_w, dst_h)
            });
            if need_rebuild {
                self.gpu_nv12 = GpuNv12Converter::create(
                    &self.device,
                    &self.context,
                    desc.Width,
                    desc.Height,
                    dst_w,
                    dst_h,
                );
                if self.gpu_nv12.is_none() {
                    self.gpu_nv12_disabled = true;
                }
            }
            if let Some(conv) = &self.gpu_nv12 {
                if let Some(frame) = conv.convert(&self.context, texture, screen, pts_us, seq) {
                    return Ok(frame);
                }
                self.gpu_nv12 = None;
                self.gpu_nv12_disabled = true;
            }
        }
        // Fallback: copy BGRA staging texture and convert+scale to NV12 on multi-core CPU.
        let bgra = self.copy_texture(texture, screen, pts_us, seq)?;
        let (dst_w, dst_h) = fit_even_size(bgra.width, bgra.height, max_w, max_h);
        bgra_to_nv12_scaled(&bgra, dst_w, dst_h)
            .map_err(|_| CaptureError::message("BGRA to NV12 conversion failed"))
    }

    fn copy_texture(
        &mut self,
        texture: &ID3D11Texture2D,
        screen: u8,
        pts_us: u64,
        seq: u64,
    ) -> Result<Frame> {
        let mut desc = D3D11_TEXTURE2D_DESC::default();
        unsafe { texture.GetDesc(&mut desc) };
        if desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM || desc.Width == 0 || desc.Height == 0 {
            return Err(CaptureError::message(
                "expected a nonempty BGRA8 desktop texture",
            ));
        }
        let source_size = (desc.Width as usize, desc.Height as usize);
        let (width, height) = rotated_dimensions(source_size, self.rotation)?;
        if self
            .staging
            .as_ref()
            .is_none_or(|(w, h, _)| (*w, *h) != (desc.Width, desc.Height))
        {
            let staging_desc = D3D11_TEXTURE2D_DESC {
                Usage: D3D11_USAGE_STAGING,
                BindFlags: 0,
                CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                MiscFlags: 0,
                ..desc
            };
            let mut staging = None;
            unsafe {
                self.device
                    .CreateTexture2D(&staging_desc, None, Some(&mut staging))
            }
            .at("create desktop staging texture")?;
            let staging = staging
                .ok_or_else(|| CaptureError::message("D3D11 returned no staging texture"))?;
            self.staging = Some((desc.Width, desc.Height, staging));
        }
        let (_, _, staging) = self.staging.as_ref().unwrap();
        let mut map = D3D11_MAPPED_SUBRESOURCE::default();
        unsafe {
            self.context.CopyResource(staging, texture);
            self.context
                .Map(staging, 0, D3D11_MAP_READ, 0, Some(&mut map))
        }
        .at("map desktop staging texture")?;
        let _mapped = MappedTexture {
            context: &self.context,
            texture: staging,
        };
        let pitch = map.RowPitch as usize;
        let (src_width, src_height) = source_size;
        let row_bytes = src_width
            .checked_mul(4)
            .ok_or_else(|| CaptureError::message("desktop row size overflows"))?;
        let bytes = (src_height - 1)
            .checked_mul(pitch)
            .and_then(|offset| offset.checked_add(row_bytes));
        let bytes = bytes
            .filter(|&len| len <= isize::MAX as usize)
            .ok_or_else(|| CaptureError::message("desktop texture size overflows"))?;
        if map.pData.is_null() || pitch < row_bytes {
            return Err(CaptureError::message("invalid mapped desktop texture"));
        }
        // SAFETY: the staging texture remains mapped for this copy. The row
        // pitch comes from D3D11 and the slice ends at the final visible pixel.
        let source = unsafe { std::slice::from_raw_parts(map.pData.cast::<u8>(), bytes) };
        let pixels = copy_bgra(source, pitch, source_size, (width, height), self.rotation);
        Ok(Frame {
            width: width as u32,
            height: height as u32,
            screen,
            pts_us,
            seq,
            data: FrameData::Bgra {
                stride: width * 4,
                pixels,
            },
        })
    }
}

fn fit_even_size(w: u32, h: u32, cap_w: u32, cap_h: u32) -> (u32, u32) {
    let (w, h) = (u64::from(w.max(2)), u64::from(h.max(2)));
    let max_w = u64::from(cap_w.min(crate::encode::h264::MAX_WIDTH).max(2));
    let max_h = u64::from(cap_h.min(crate::encode::h264::MAX_HEIGHT).max(2));
    let (w, h) = if w <= max_w && h <= max_h {
        (w, h)
    } else if w * max_h > h * max_w {
        (max_w, h * max_w / w)
    } else {
        (w * max_h / h, max_h)
    };
    (((w as u32) & !1).max(2), ((h as u32) & !1).max(2))
}

struct AcquiredFrame(Option<IDXGIOutputDuplication>);

impl AcquiredFrame {
    fn release(mut self) -> WinResult<()> {
        unsafe { self.0.take().unwrap().ReleaseFrame() }
    }
}

impl Drop for AcquiredFrame {
    fn drop(&mut self) {
        if let Some(duplication) = &self.0 {
            let _ = unsafe { duplication.ReleaseFrame() };
        }
    }
}

struct MappedTexture<'a> {
    context: &'a ID3D11DeviceContext,
    texture: &'a ID3D11Texture2D,
}

impl Drop for MappedTexture<'_> {
    fn drop(&mut self) {
        unsafe { self.context.Unmap(self.texture, 0) };
    }
}

fn rotated_dimensions(
    size: (usize, usize),
    rotation: DXGI_MODE_ROTATION,
) -> Result<(usize, usize)> {
    match rotation {
        DXGI_MODE_ROTATION_ROTATE90 | DXGI_MODE_ROTATION_ROTATE270 => Ok((size.1, size.0)),
        DXGI_MODE_ROTATION_UNSPECIFIED
        | DXGI_MODE_ROTATION_IDENTITY
        | DXGI_MODE_ROTATION_ROTATE180 => Ok(size),
        _ => Err(CaptureError::message("unknown DXGI output rotation")),
    }
}

fn copy_bgra(
    source: &[u8],
    pitch: usize,
    (src_width, src_height): (usize, usize),
    (width, height): (usize, usize),
    rotation: DXGI_MODE_ROTATION,
) -> Vec<u8> {
    let stride = width * 4;
    let mut pixels = vec![0; stride * height];
    if matches!(
        rotation,
        DXGI_MODE_ROTATION_UNSPECIFIED | DXGI_MODE_ROTATION_IDENTITY
    ) {
        for (dest, row) in pixels.chunks_exact_mut(stride).zip(source.chunks(pitch)) {
            dest.copy_from_slice(&row[..stride]);
        }
    } else {
        for (y, row) in pixels.chunks_exact_mut(stride).enumerate() {
            for (x, pixel) in row.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                let (sx, sy) = match rotation {
                    DXGI_MODE_ROTATION_ROTATE90 => (y, src_height - 1 - x),
                    DXGI_MODE_ROTATION_ROTATE180 => (src_width - 1 - x, src_height - 1 - y),
                    DXGI_MODE_ROTATION_ROTATE270 => (src_width - 1 - y, x),
                    _ => unreachable!(),
                };
                let offset = sy * pitch + sx * 4;
                pixel.copy_from_slice(&source[offset..offset + 4]);
            }
        }
    }
    pixels
}

fn copy_nv12_planes(
    raw: &[u8],
    pitch: usize,
    dst_w: usize,
    dst_h: usize,
) -> Option<(Vec<u8>, Vec<u8>)> {
    if pitch < dst_w {
        return None;
    }
    let uv_rows = dst_h / 2;
    let total_rows = dst_h.checked_add(uv_rows)?;
    let required = pitch.checked_mul(total_rows)?;
    if raw.len() < required {
        return None;
    }
    let y_bytes = dst_w.checked_mul(dst_h)?;
    let uv_bytes = dst_w.checked_mul(uv_rows)?;
    let uv_offset = pitch.checked_mul(dst_h)?;

    let mut y = Vec::with_capacity(y_bytes);
    unsafe {
        let dst = y.as_mut_ptr();
        if pitch == dst_w {
            std::ptr::copy_nonoverlapping(raw.as_ptr(), dst, y_bytes);
        } else {
            for row in 0..dst_h {
                std::ptr::copy_nonoverlapping(
                    raw.as_ptr().add(row * pitch),
                    dst.add(row * dst_w),
                    dst_w,
                );
            }
        }
        // SAFETY: Every byte in `[0..y_bytes)` was written above.
        y.set_len(y_bytes);
    }

    let mut uv = Vec::with_capacity(uv_bytes);
    unsafe {
        let src = raw.as_ptr().add(uv_offset);
        let dst = uv.as_mut_ptr();
        if pitch == dst_w {
            std::ptr::copy_nonoverlapping(src, dst, uv_bytes);
        } else {
            for row in 0..uv_rows {
                std::ptr::copy_nonoverlapping(
                    src.add(row * pitch),
                    dst.add(row * dst_w),
                    dst_w,
                );
            }
        }
        // SAFETY: Every byte in `[0..uv_bytes)` was written above.
        uv.set_len(uv_bytes);
    }

    Some((y, uv))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn copies_nv12_planes_tight_and_padded_without_zero_fill() {
        // 4x4 NV12 with pitch=6 (2 bytes padding per row): 4 Y rows + 2 UV rows = 36 bytes.
        let mut raw = vec![0xeeu8; 6 * 6];
        for row in 0..4usize {
            for col in 0..4usize {
                raw[row * 6 + col] = (row * 10 + col + 1) as u8;
            }
        }
        for row in 0..2usize {
            for col in 0..4usize {
                raw[(4 + row) * 6 + col] = (100 + row * 10 + col) as u8;
            }
        }
        let (y, uv) = copy_nv12_planes(&raw, 6, 4, 4).unwrap();
        assert_eq!(
            y,
            vec![1, 2, 3, 4, 11, 12, 13, 14, 21, 22, 23, 24, 31, 32, 33, 34]
        );
        assert_eq!(uv, vec![100, 101, 102, 103, 110, 111, 112, 113]);

        // Tight pitch == dst_w.
        let mut tight = y.clone();
        tight.extend_from_slice(&uv);
        let (y2, uv2) = copy_nv12_planes(&tight, 4, 4, 4).unwrap();
        assert_eq!(y2, y);
        assert_eq!(uv2, uv);

        // Rejects truncated input or pitch < dst_w.
        assert!(copy_nv12_planes(&tight[..tight.len() - 1], 4, 4, 4).is_none());
        assert!(copy_nv12_planes(&tight, 3, 4, 4).is_none());
    }

    #[test]
    fn copies_padded_rows_and_rotates_clockwise() {
        let source: Vec<_> = [1, 2, 3, 99, 4, 5, 6]
            .into_iter()
            .flat_map(|value| [value, 0, 0, 0])
            .collect();
        for (rotation, dimensions, expected) in [
            (DXGI_MODE_ROTATION_IDENTITY, (3, 2), [1, 2, 3, 4, 5, 6]),
            (DXGI_MODE_ROTATION_ROTATE90, (2, 3), [4, 1, 5, 2, 6, 3]),
            (DXGI_MODE_ROTATION_ROTATE180, (3, 2), [6, 5, 4, 3, 2, 1]),
            (DXGI_MODE_ROTATION_ROTATE270, (2, 3), [3, 6, 2, 5, 1, 4]),
        ] {
            assert_eq!(rotated_dimensions((3, 2), rotation).unwrap(), dimensions);
            let pixels = copy_bgra(&source, 16, (3, 2), dimensions, rotation);
            assert_eq!(
                pixels.iter().step_by(4).copied().collect::<Vec<_>>(),
                expected
            );
        }
    }
}
