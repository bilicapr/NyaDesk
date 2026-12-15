use std::fmt;
use std::sync::Arc;
use std::time::{Duration, Instant};

use ::windows::Win32::Foundation::{E_ACCESSDENIED, POINT, RECT};
use ::windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use ::windows::Win32::Graphics::Direct3D11::{
    D3D11_BIND_RENDER_TARGET, D3D11_BIND_SHADER_RESOURCE, D3D11_CPU_ACCESS_READ,
    D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_CREATE_DEVICE_VIDEO_SUPPORT, D3D11_MAP_READ,
    D3D11_MAPPED_SUBRESOURCE, D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC, D3D11_USAGE_DEFAULT,
    D3D11_USAGE_STAGING, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE, D3D11_VIDEO_PROCESSOR_COLOR_SPACE,
    D3D11_VIDEO_COLOR, D3D11_VIDEO_COLOR_0, D3D11_VIDEO_COLOR_RGBA,
    D3D11_VIDEO_PROCESSOR_CONTENT_DESC, D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC,
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC_0, D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC,
    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC_0, D3D11_VIDEO_PROCESSOR_ROTATION,
    D3D11_VIDEO_PROCESSOR_ROTATION_90, D3D11_VIDEO_PROCESSOR_ROTATION_180,
    D3D11_VIDEO_PROCESSOR_ROTATION_270, D3D11_VIDEO_PROCESSOR_ROTATION_IDENTITY,
    D3D11_VIDEO_PROCESSOR_STREAM, D3D11_VIDEO_USAGE_PLAYBACK_NORMAL,
    D3D11_VPIV_DIMENSION_TEXTURE2D, D3D11_VPOV_DIMENSION_TEXTURE2D, D3D11CreateDevice,
    ID3D11Device, ID3D11DeviceContext, ID3D11Multithread, ID3D11Texture2D, ID3D11VideoContext,
    ID3D11VideoDevice, ID3D11VideoProcessor, ID3D11VideoProcessorEnumerator,
    ID3D11VideoProcessorOutputView,
};
use ::windows::Win32::Graphics::Dxgi::Common::{
    DXGI_FORMAT, DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_FORMAT_NV12, DXGI_FORMAT_R10G10B10A2_UNORM,
    DXGI_FORMAT_R16G16B16A16_FLOAT, DXGI_MODE_ROTATION, DXGI_MODE_ROTATION_IDENTITY,
    DXGI_MODE_ROTATION_ROTATE90, DXGI_MODE_ROTATION_ROTATE180, DXGI_MODE_ROTATION_ROTATE270,
    DXGI_MODE_ROTATION_UNSPECIFIED, DXGI_RATIONAL, DXGI_SAMPLE_DESC,
};
use ::windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory1, DXGI_ERROR_ACCESS_DENIED, DXGI_ERROR_ACCESS_LOST,
    DXGI_ERROR_NOT_CURRENTLY_AVAILABLE, DXGI_ERROR_NOT_FOUND, DXGI_ERROR_SESSION_DISCONNECTED,
    DXGI_ERROR_UNSUPPORTED, DXGI_ERROR_WAIT_TIMEOUT, DXGI_OUTDUPL_FRAME_INFO, IDXGIFactory1,
    IDXGIOutput1, IDXGIOutput5, IDXGIOutputDuplication,
};
use ::windows::Win32::Graphics::Gdi::{
    BI_RGB, BITMAPINFO, BITMAPINFOHEADER, BitBlt, CreateCompatibleBitmap, CreateCompatibleDC,
    DIB_RGB_COLORS, DeleteDC, DeleteObject, GetDC, GetDIBits, HBITMAP, HDC, HGDIOBJ,
    MONITOR_DEFAULTTOPRIMARY, MonitorFromPoint, ReleaseDC, SRCCOPY, SelectObject,
};
use ::windows::core::{Error as WinError, Interface, Result as WinResult};

use super::Canvas;
use crate::convert::{bgra_to_i420_scaled_into, bgra_to_nv12_scaled_into};
use crate::frame::{ColorRange, ColorSpace, D3d11Texture, Frame, FrameData};

const GPU_RING_SLOTS: usize = 3;
const STAGING_RING_SLOTS: usize = 2;

/// Desired output format for [`DesktopCapture::next_capture_frame`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CaptureTarget {
    /// Zero-copy D3D11 NV12 GPU texture when available; falls back to CPU NV12.
    D3d11Nv12,
    /// CPU-accessible NV12 planes (GPU VideoProcessor + staging ring, or CPU fallback).
    CpuNv12,
    /// CPU-accessible I420 planes directly (avoids double NV12→I420 for software encoders).
    CpuI420,
}

#[derive(Clone, Debug)]
pub struct MonitorInfo {
    pub index: u8,
    pub name: String,
    pub left: i32,
    pub top: i32,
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
    let mut entries: Vec<(bool, String, i32, i32, u32, u32)> = Vec::new();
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
            entries.push((is_primary, name, rect.left, rect.top, width, height));
        }
    }
    // Primary monitor always comes first as index 0.
    entries.sort_by_key(|(is_primary, _, _, _, _, _)| u8::from(!*is_primary));
    entries
        .into_iter()
        .enumerate()
        .take(16)
        .map(|(i, (primary, name, left, top, width, height))| MonitorInfo {
            index: i as u8,
            name,
            left,
            top,
            width,
            height,
            primary,
        })
        .collect()
}

#[derive(Debug)]
pub struct CaptureError {
    operation: &'static str,
    /// Runtime context such as the texture format that was actually returned.
    detail: Option<String>,
    source: Option<WinError>,
    /// The desktop texture used a format this backend cannot read (HDR/10-bit).
    unsupported_format: bool,
    /// The desktop is temporarily not capturable (empty / 0x0 desktop texture
    /// while the monitor sleeps or the resolution changes, or the GDI BitBlt
    /// fallback is temporarily unavailable). This is a recoverable state and
    /// must not burn the host's fatal frame-retry budget.
    desktop_unavailable: bool,
}

impl CaptureError {
    fn message(operation: &'static str) -> Self {
        Self {
            operation,
            detail: None,
            source: None,
            unsupported_format: false,
            desktop_unavailable: false,
        }
    }

    #[allow(dead_code)]
    fn message_detail(operation: &'static str, detail: impl Into<String>) -> Self {
        Self {
            operation,
            detail: Some(detail.into()),
            source: None,
            unsupported_format: false,
            desktop_unavailable: false,
        }
    }

    fn unsupported_format(operation: &'static str, detail: impl Into<String>) -> Self {
        Self {
            operation,
            detail: Some(detail.into()),
            source: None,
            unsupported_format: true,
            desktop_unavailable: false,
        }
    }

    /// The desktop cannot be captured right now but should be retried later
    /// without counting towards the fatal session teardown budget.
    fn desktop_unavailable(operation: &'static str, detail: impl Into<String>) -> Self {
        Self {
            operation,
            detail: Some(detail.into()),
            source: None,
            unsupported_format: false,
            desktop_unavailable: true,
        }
    }

    fn is_unsupported_format(&self) -> bool {
        self.unsupported_format
    }

    fn from_win(operation: &'static str, source: WinError) -> Self {
        Self {
            operation,
            detail: None,
            source: Some(source),
            unsupported_format: false,
            desktop_unavailable: false,
        }
    }

    fn is_access_lost(&self) -> bool {
        self.source
            .as_ref()
            .is_some_and(|error| error.code() == DXGI_ERROR_ACCESS_LOST)
    }

    /// True when capture failed due to a recoverable desktop transition such as
    /// UAC elevation, lock screen, fast user switch, or temporary session disconnect.
    pub fn is_transient_desktop_blocked(&self) -> bool {
        if self.desktop_unavailable {
            return true;
        }
        self.source.as_ref().is_some_and(|error| {
            matches!(
                error.code(),
                E_ACCESSDENIED
                    | DXGI_ERROR_ACCESS_DENIED
                    | DXGI_ERROR_ACCESS_LOST
                    | DXGI_ERROR_SESSION_DISCONNECTED
                    | DXGI_ERROR_NOT_CURRENTLY_AVAILABLE
            )
        })
    }

    fn is_duplication_unsupported(&self) -> bool {
        self.source.as_ref().is_some_and(|error| {
            matches!(
                error.code(),
                DXGI_ERROR_UNSUPPORTED | DXGI_ERROR_NOT_CURRENTLY_AVAILABLE
            )
        })
    }
}

/// Classifies a desktop texture descriptor before any copy or readback.
///
/// A zero-sized texture means the desktop is temporarily unavailable (monitor
/// asleep / mode switch), not a fatal error. A non-empty texture in a format
/// this backend cannot read is reported as `unsupported_format` so capture can
/// degrade to GDI BitBlt instead of retrying the same frame forever.
fn desktop_texture_error(
    width: u32,
    height: u32,
    format: DXGI_FORMAT,
    supported_format: bool,
    unsupported_operation: &'static str,
) -> Option<CaptureError> {
    if width == 0 || height == 0 {
        return Some(CaptureError::desktop_unavailable(
            "desktop texture is empty",
            format!("format={}, {}x{}", format.0, width, height),
        ));
    }
    if !supported_format {
        return Some(CaptureError::unsupported_format(
            unsupported_operation,
            format!("format={}, {}x{}", format.0, width, height),
        ));
    }
    None
}

impl fmt::Display for CaptureError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.operation)?;
        if let Some(detail) = &self.detail {
            write!(f, ": {detail}")?;
        }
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

/// DXGI Desktop Duplication (with HDR `DuplicateOutput1` and GDI fallback)
/// for a selected monitor (default: primary, 0).
pub struct DesktopCapture {
    pipeline: Option<Pipeline>,
    gdi_fallback: Option<GdiFallback>,
    screen: u8,
    start: Instant,
    next_seq: u64,
    scratch: ScratchPool,
}

#[derive(Default)]
struct ScratchPool {
    y: Vec<u8>,
    uv: Vec<u8>,
    u: Vec<u8>,
    v: Vec<u8>,
    bgra: Vec<u8>,
}

impl DesktopCapture {
    pub fn new() -> Result<Self> {
        Self::new_for_screen(0)
    }

    pub fn new_for_screen(screen: u8) -> Result<Self> {
        let mut gdi_fallback = None;
        let pipeline = match Pipeline::open(screen) {
            Ok(p) => Some(p),
            Err(err) if err.is_duplication_unsupported() => {
                gdi_fallback = GdiFallback::open(screen).ok();
                if gdi_fallback.is_none() {
                    return Err(err);
                }
                None
            }
            Err(err) => return Err(err),
        };
        Ok(Self {
            pipeline,
            gdi_fallback,
            screen,
            start: Instant::now(),
            next_seq: 0,
            scratch: ScratchPool::default(),
        })
    }

    /// Returns a consumed CPU frame's buffers to the internal scratch pool so
    /// subsequent CPU-fallback frames avoid multi-MB heap allocations.
    pub fn recycle_frame(&mut self, frame: Frame) {
        match frame.data {
            FrameData::Nv12 { y, uv, .. } => {
                self.scratch.y = y;
                self.scratch.uv = uv;
            }
            FrameData::I420 {
                planes: [y, u, v], ..
            } => {
                self.scratch.y = y;
                self.scratch.u = u;
                self.scratch.v = v;
            }
            FrameData::Bgra { pixels, .. } => {
                self.scratch.bgra = pixels;
            }
            FrameData::D3d11Nv12 { .. } => {}
        }
    }

    pub fn screen(&self) -> u8 {
        self.screen
    }

    pub fn switch_screen(&mut self, screen: u8) -> Result<()> {
        if self.screen == screen && (self.pipeline.is_some() || self.gdi_fallback.is_some()) {
            return Ok(());
        }
        self.gdi_fallback = None;
        match Pipeline::open(screen) {
            Ok(p) => self.pipeline = Some(p),
            Err(err) if err.is_duplication_unsupported() => {
                self.pipeline = None;
                self.gdi_fallback = Some(GdiFallback::open(screen)?);
            }
            Err(err) => return Err(err),
        }
        self.screen = screen;
        Ok(())
    }

    /// Returns `None` on a DXGI wait timeout. Re-enumerates the output once
    /// when desktop duplication is lost, keeping the sequence and timebase.
    pub fn next_frame(&mut self, timeout: Duration) -> Result<Option<Frame>> {
        self.next_inner(timeout, None)
    }

    /// Captures and converts to CPU NV12 at `(max_width, max_height)` cap
    /// using the GPU D3D11 VideoProcessor when available.
    pub fn next_nv12_frame(
        &mut self,
        timeout: Duration,
        max_width: u32,
        max_height: u32,
    ) -> Result<Option<Frame>> {
        self.next_capture_frame(timeout, max_width, max_height, CaptureTarget::CpuNv12)
    }

    /// Captures directly into the requested [`CaptureTarget`], enabling zero-copy
    /// `FrameData::D3d11Nv12` for GPU hardware encoders and direct BGRA→I420 for
    /// software encoders.
    pub fn next_capture_frame(
        &mut self,
        timeout: Duration,
        max_width: u32,
        max_height: u32,
        target: CaptureTarget,
    ) -> Result<Option<Frame>> {
        self.next_inner(timeout, Some((max_width, max_height, target, false)))
    }

    /// Scale to a fixed 4:2:0 canvas rather than merely capping the source.
    pub fn next_canvas_frame(
        &mut self,
        timeout: Duration,
        width: u32,
        height: u32,
        target: CaptureTarget,
    ) -> Result<Option<Frame>> {
        self.next_inner(timeout, Some((width, height, target, true)))
    }

    fn next_inner(
        &mut self,
        timeout: Duration,
        cap_target: Option<(u32, u32, CaptureTarget, bool)>,
    ) -> Result<Option<Frame>> {
        if let Some(gdi) = &mut self.gdi_fallback {
            let pts_us = self.start.elapsed().as_micros() as u64;
            let seq = self.next_seq;
            let frame = gdi.grab(self.screen, pts_us, seq, cap_target, &mut self.scratch)?;
            self.next_seq += 1;
            return Ok(Some(frame));
        }

        let started = Instant::now();
        for attempt in 0..=1 {
            if self.pipeline.is_none() {
                match Pipeline::open(self.screen) {
                    Ok(p) => self.pipeline = Some(p),
                    Err(err) if err.is_duplication_unsupported() => {
                        let gdi = GdiFallback::open(self.screen)?;
                        self.gdi_fallback = Some(gdi);
                        let pts_us = self.start.elapsed().as_micros() as u64;
                        let seq = self.next_seq;
                        let frame = self.gdi_fallback.as_mut().unwrap().grab(
                            self.screen,
                            pts_us,
                            seq,
                            cap_target,
                            &mut self.scratch,
                        )?;
                        self.next_seq += 1;
                        return Ok(Some(frame));
                    }
                    Err(err) => return Err(err),
                }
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
                cap_target,
                &mut self.scratch,
            );
            match result {
                Err(error) if error.is_unsupported_format() => {
                    // HDR / 10-bit desktop: duplication can only hand back its
                    // native format, which the CPU path cannot read. BitBlt
                    // composites the desktop to SDR, so switch capture to GDI
                    // for good and deliver this frame from there.
                    eprintln!("[capture] unsupported desktop format: {error}; switching to GDI BitBlt");
                    self.pipeline = None;
                    let gdi = GdiFallback::open(self.screen)?;
                    self.gdi_fallback = Some(gdi);
                    let pts_us = self.start.elapsed().as_micros() as u64;
                    let seq = self.next_seq;
                    let frame = self.gdi_fallback.as_mut().unwrap().grab(
                        self.screen,
                        pts_us,
                        seq,
                        cap_target,
                        &mut self.scratch,
                    )?;
                    self.next_seq += 1;
                    return Ok(Some(frame));
                }
                Err(error) if error.is_access_lost() => {
                    eprintln!("[capture] duplication access lost: {error}; reopening");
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

struct GdiFallback {
    left: i32,
    top: i32,
    width: u32,
    height: u32,
    /// Screen-compatible memory DC + bitmap reused across frames (W-N8);
    /// rebuilt only when the target geometry changes.
    surface: Option<GdiSurface>,
}

struct GdiSurface {
    mem_dc: HDC,
    bitmap: HBITMAP,
    old: HGDIOBJ,
    width: u32,
    height: u32,
}

/// GDI BitBlt fallback fails while the desktop is locked, asleep, or changing
/// display mode. Treat it as a recoverable display state, not a fatal capture
/// error, so the host keeps the session alive and retries.
const GDI_FALLBACK_DETAIL: &str = "the desktop is locked, asleep, or changing display mode";

impl GdiSurface {
    fn create(width: u32, height: u32) -> Result<Self> {
        unsafe {
            let screen_dc = GetDC(None);
            if screen_dc.is_invalid() {
                return Err(CaptureError::desktop_unavailable(
                    "GDI GetDC failed",
                    GDI_FALLBACK_DETAIL,
                ));
            }
            let mem_dc = CreateCompatibleDC(Some(screen_dc));
            if mem_dc.is_invalid() {
                let _ = ReleaseDC(None, screen_dc);
                return Err(CaptureError::desktop_unavailable(
                    "GDI CreateCompatibleDC failed",
                    GDI_FALLBACK_DETAIL,
                ));
            }
            let bitmap = CreateCompatibleBitmap(screen_dc, width as i32, height as i32);
            if bitmap.is_invalid() {
                let _ = DeleteDC(mem_dc);
                let _ = ReleaseDC(None, screen_dc);
                return Err(CaptureError::desktop_unavailable(
                    "GDI CreateCompatibleBitmap failed",
                    GDI_FALLBACK_DETAIL,
                ));
            }
            let old = SelectObject(mem_dc, bitmap.into());
            let _ = ReleaseDC(None, screen_dc);
            Ok(Self {
                mem_dc,
                bitmap,
                old,
                width,
                height,
            })
        }
    }
}

impl Drop for GdiSurface {
    fn drop(&mut self) {
        unsafe {
            let _ = SelectObject(self.mem_dc, self.old);
            let _ = DeleteObject(self.bitmap.into());
            let _ = DeleteDC(self.mem_dc);
        }
    }
}

impl GdiFallback {
    fn open(screen: u8) -> Result<Self> {
        let monitors = list_monitors();
        let info = monitors
            .get(screen as usize)
            .or_else(|| monitors.first())
            .ok_or_else(|| {
                CaptureError::desktop_unavailable("no monitor available for GDI fallback", GDI_FALLBACK_DETAIL)
            })?;
        if info.width == 0 || info.height == 0 {
            return Err(CaptureError::desktop_unavailable(
                "empty monitor dimensions for GDI fallback",
                GDI_FALLBACK_DETAIL,
            ));
        }
        Ok(Self {
            left: info.left,
            top: info.top,
            width: info.width,
            height: info.height,
            surface: None,
        })
    }

    /// Returns the cached DC/bitmap, recreating them only after a geometry change.
    fn cached_surface(&mut self) -> Result<&GdiSurface> {
        let stale = self.surface.as_ref().map_or(true, |surface| {
            surface.width != self.width || surface.height != self.height
        });
        if stale {
            self.surface = Some(GdiSurface::create(self.width, self.height)?);
        }
        Ok(self.surface.as_ref().expect("GDI surface was just created"))
    }

    fn grab(
        &mut self,
        screen: u8,
        pts_us: u64,
        seq: u64,
        cap_target: Option<(u32, u32, CaptureTarget, bool)>,
        scratch: &mut ScratchPool,
    ) -> Result<Frame> {
        let (left, top) = (self.left, self.top);
        let width = self.width;
        let height = self.height;
        let w = width as i32;
        let h = height as i32;
        let stride = width as usize * 4;
        let byte_len = stride * height as usize;
        let surface = self.cached_surface()?;

        unsafe {
            let screen_dc = GetDC(None);
            if screen_dc.is_invalid() {
                return Err(CaptureError::desktop_unavailable(
                    "GDI GetDC failed",
                    GDI_FALLBACK_DETAIL,
                ));
            }
            let blt = BitBlt(surface.mem_dc, 0, 0, w, h, Some(screen_dc), left, top, SRCCOPY);
            let _ = ReleaseDC(None, screen_dc);
            if blt.is_err() {
                return Err(CaptureError::desktop_unavailable(
                    "GDI BitBlt failed",
                    GDI_FALLBACK_DETAIL,
                ));
            }

            let mut bmi = BITMAPINFO::default();
            bmi.bmiHeader = BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: w,
                biHeight: -h, // top-down BGRA
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            };
            scratch.bgra.resize(byte_len, 0);
            let lines = GetDIBits(
                surface.mem_dc,
                surface.bitmap,
                0,
                height,
                Some(scratch.bgra.as_mut_ptr().cast()),
                &mut bmi,
                DIB_RGB_COLORS,
            );
            if lines == 0 {
                return Err(CaptureError::desktop_unavailable(
                    "GDI GetDIBits failed",
                    GDI_FALLBACK_DETAIL,
                ));
            }
        }

        let bgra_frame = Frame {
            width,
            height,
            screen,
            pts_us,
            seq,
            color_space: ColorSpace::Bt601,
            color_range: ColorRange::Full,
            data: FrameData::Bgra {
                stride,
                pixels: std::mem::take(&mut scratch.bgra),
            },
        };
        let Some((max_w, max_h, target, fixed)) = cap_target else {
            return Ok(bgra_frame);
        };
        let canvas = frame_layout(width, height, max_w, max_h, fixed);
        convert_bgra(bgra_frame, canvas, target, scratch)
    }
}

struct GpuNv12Converter {
    video_device: ID3D11VideoDevice,
    video_context: ID3D11VideoContext,
    enumerator: ID3D11VideoProcessorEnumerator,
    processor: ID3D11VideoProcessor,
    /// Multi-slot GPU NV12 texture ring for zero-copy hardware encoding.
    gpu_ring: Vec<Arc<D3d11Texture>>,
    output_views: Vec<ID3D11VideoProcessorOutputView>,
    /// 2-slot staging ring for CPU readback fallback (reduces synchronous GPU stalls).
    staging_ring: Vec<ID3D11Texture2D>,
    next_slot: usize,
    staging_slot: usize,
    src_size: (u32, u32),
    canvas: Canvas,
    rotation: DXGI_MODE_ROTATION,
    color_space: ColorSpace,
}

impl GpuNv12Converter {
    #[allow(clippy::too_many_arguments)]
    fn create(
        device: &ID3D11Device,
        context: &ID3D11DeviceContext,
        src_w: u32,
        src_h: u32,
        canvas: Canvas,
        rotation: DXGI_MODE_ROTATION,
        color_space: ColorSpace,
    ) -> Option<Self> {
        let (dst_w, dst_h) = (canvas.w, canvas.h);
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
            BindFlags: (D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE).0 as u32,
            CPUAccessFlags: 0,
            MiscFlags: 0,
        };
        let out_desc = D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC {
            ViewDimension: D3D11_VPOV_DIMENSION_TEXTURE2D,
            Anonymous: D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC_0 {
                Texture2D: ::windows::Win32::Graphics::Direct3D11::D3D11_TEX2D_VPOV { MipSlice: 0 },
            },
        };

        let mut gpu_ring = Vec::with_capacity(GPU_RING_SLOTS);
        let mut output_views = Vec::with_capacity(GPU_RING_SLOTS);
        for _ in 0..GPU_RING_SLOTS {
            let mut tex = None;
            unsafe { device.CreateTexture2D(&gpu_desc, None, Some(&mut tex)) }.ok()?;
            let tex = tex?;
            let mut view = None;
            unsafe {
                video_device.CreateVideoProcessorOutputView(
                    &tex,
                    &enumerator,
                    &out_desc,
                    Some(&mut view),
                )
            }
            .ok()?;
            output_views.push(view?);
            gpu_ring.push(Arc::new(D3d11Texture {
                device: device.clone(),
                context: context.clone(),
                texture: tex,
                subresource: 0,
            }));
        }

        let staging_desc = D3D11_TEXTURE2D_DESC {
            Usage: D3D11_USAGE_STAGING,
            BindFlags: 0,
            CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
            ..gpu_desc
        };
        let mut staging_ring = Vec::with_capacity(STAGING_RING_SLOTS);
        for _ in 0..STAGING_RING_SLOTS {
            let mut stg = None;
            unsafe { device.CreateTexture2D(&staging_desc, None, Some(&mut stg)) }.ok()?;
            staging_ring.push(stg?);
        }

        let src_rect = RECT {
            left: 0,
            top: 0,
            right: src_w as i32,
            bottom: src_h as i32,
        };
        let content = RECT {
            left: canvas.x as i32,
            top: canvas.y as i32,
            right: (canvas.x + canvas.cw) as i32,
            bottom: (canvas.y + canvas.ch) as i32,
        };
        let dst_rect = RECT {
            left: 0,
            top: 0,
            right: dst_w as i32,
            bottom: dst_h as i32,
        };
        let vp_rot: D3D11_VIDEO_PROCESSOR_ROTATION = match rotation {
            DXGI_MODE_ROTATION_ROTATE90 => D3D11_VIDEO_PROCESSOR_ROTATION_90,
            DXGI_MODE_ROTATION_ROTATE180 => D3D11_VIDEO_PROCESSOR_ROTATION_180,
            DXGI_MODE_ROTATION_ROTATE270 => D3D11_VIDEO_PROCESSOR_ROTATION_270,
            _ => D3D11_VIDEO_PROCESSOR_ROTATION_IDENTITY,
        };
        // Explicit color space configuration so GPU output matches encoder VUI
        // and client shader flags (no driver-dependent BT.601 vs BT.709 mismatch).
        let in_cs = D3D11_VIDEO_PROCESSOR_COLOR_SPACE {
            // Usage=0, RGB_Range=0 (full), Nominal_Range=2 (0..255)
            _bitfield: 2 << 4,
        };
        let out_cs = D3D11_VIDEO_PROCESSOR_COLOR_SPACE {
            // Usage=0, YCbCr_Matrix=(1 for BT.709, 0 for BT.601), Nominal_Range=1 (16..235)
            _bitfield: ((u32::from(color_space == ColorSpace::Bt709)) << 2) | (1 << 4),
        };
        unsafe {
            video_context.VideoProcessorSetStreamSourceRect(&processor, 0, true, Some(&src_rect));
            // Paint the entire output (including reused slots); only inset the stream.
            video_context.VideoProcessorSetStreamDestRect(&processor, 0, true, Some(&content));
            if canvas.cw != dst_w || canvas.ch != dst_h {
                let black = D3D11_VIDEO_COLOR {
                    Anonymous: D3D11_VIDEO_COLOR_0 {
                        RGBA: D3D11_VIDEO_COLOR_RGBA { R: 0., G: 0., B: 0., A: 1. },
                    },
                };
                video_context.VideoProcessorSetOutputBackgroundColor(&processor, false, &black);
            }
            video_context.VideoProcessorSetOutputTargetRect(&processor, true, Some(&dst_rect));
            video_context.VideoProcessorSetStreamRotation(
                &processor,
                0,
                vp_rot != D3D11_VIDEO_PROCESSOR_ROTATION_IDENTITY,
                vp_rot,
            );
            video_context.VideoProcessorSetStreamColorSpace(&processor, 0, &in_cs);
            video_context.VideoProcessorSetOutputColorSpace(&processor, &out_cs);
        }

        Some(Self {
            video_device,
            video_context,
            enumerator,
            processor,
            gpu_ring,
            output_views,
            staging_ring,
            next_slot: 0,
            staging_slot: 0,
            src_size: (src_w, src_h),
            canvas,
            rotation,
            color_space,
        })
    }

    fn pick_free_slot(&mut self) -> usize {
        for offset in 0..self.gpu_ring.len() {
            let idx = (self.next_slot + offset) % self.gpu_ring.len();
            if Arc::strong_count(&self.gpu_ring[idx]) == 1 {
                self.next_slot = (idx + 1) % self.gpu_ring.len();
                return idx;
            }
        }
        let idx = self.next_slot % self.gpu_ring.len();
        self.next_slot = (idx + 1) % self.gpu_ring.len();
        idx
    }

    fn blt_into_slot(&self, slot: usize, src_texture: &ID3D11Texture2D) -> Option<()> {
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
                &self.output_views[slot],
                0,
                std::slice::from_ref(&stream),
            )
        };
        // CRITICAL: release the VideoProcessorInputView (and its COM reference
        // to the DXGI desktop texture) BEFORE ReleaseFrame() is called!
        unsafe {
            std::mem::ManuallyDrop::drop(&mut stream.pInputSurface);
        }
        blt_res.ok()
    }

    /// Zero-copy GPU path: converts BGRA/HDR desktop texture to NV12 on GPU
    /// and returns an `Arc<D3d11Texture>` without any PCIe readback or CPU copy.
    fn convert_gpu(
        &mut self,
        context: &ID3D11DeviceContext,
        src_texture: &ID3D11Texture2D,
        screen: u8,
        pts_us: u64,
        seq: u64,
    ) -> Option<Frame> {
        let slot = self.pick_free_slot();
        self.blt_into_slot(slot, src_texture)?;
        unsafe { context.Flush() };
        Some(Frame {
            width: self.canvas.w,
            height: self.canvas.h,
            screen,
            pts_us,
            seq,
            color_space: self.color_space,
            color_range: ColorRange::Limited,
            data: FrameData::D3d11Nv12 {
                surface: Arc::clone(&self.gpu_ring[slot]),
            },
        })
    }

    /// CPU readback path using the 2-slot staging ring and scratch buffers.
    fn convert_cpu(
        &mut self,
        context: &ID3D11DeviceContext,
        src_texture: &ID3D11Texture2D,
        screen: u8,
        pts_us: u64,
        seq: u64,
        scratch: &mut ScratchPool,
    ) -> Option<Frame> {
        let slot = self.pick_free_slot();
        self.blt_into_slot(slot, src_texture)?;
        let stg_idx = self.staging_slot;
        self.staging_slot = (self.staging_slot + 1) % self.staging_ring.len();
        let staging = &self.staging_ring[stg_idx];

        let (dst_w, dst_h) = (self.canvas.w as usize, self.canvas.h as usize);
        let mut map = D3D11_MAPPED_SUBRESOURCE::default();
        unsafe {
            context.CopyResource(staging, &self.gpu_ring[slot].texture);
            context
                .Map(staging, 0, D3D11_MAP_READ, 0, Some(&mut map))
                .ok()?;
        }
        let _mapped = MappedTexture {
            context,
            texture: staging,
        };
        let pitch = map.RowPitch as usize;
        if map.pData.is_null() || pitch < dst_w {
            return None;
        }
        let uv_rows = dst_h / 2;
        let total_rows = dst_h + uv_rows;
        let bytes = pitch.checked_mul(total_rows)?;
        let raw = unsafe { std::slice::from_raw_parts(map.pData.cast::<u8>(), bytes) };
        copy_nv12_planes_into(raw, pitch, dst_w, dst_h, &mut scratch.y, &mut scratch.uv)?;

        Some(Frame {
            width: self.canvas.w,
            height: self.canvas.h,
            screen,
            pts_us,
            seq,
            color_space: self.color_space,
            color_range: ColorRange::Limited,
            data: FrameData::Nv12 {
                y_stride: dst_w,
                uv_stride: dst_w,
                y: std::mem::take(&mut scratch.y),
                uv: std::mem::take(&mut scratch.uv),
            },
        })
    }
}

struct Pipeline {
    duplication: IDXGIOutputDuplication,
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    staging: Option<(u32, u32, [ID3D11Texture2D; 2], usize)>,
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
        let (mut device, mut context) = (None, None);
        // Request VIDEO_SUPPORT first for hardware VideoProcessor BGRA/HDR->NV12;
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
        // Enable D3D11 multithread protection so Capture and Encode threads can
        // safely share GPU NV12 textures without race conditions.
        if let Ok(mt) = device.cast::<ID3D11Multithread>() {
            let _ = unsafe { mt.SetMultithreadProtected(true) };
        }

        // Ask for SDR BGRA8 only first: Windows tone-maps an HDR / 10-bit
        // desktop for a BGRA8 request, which keeps the CPU fallback in
        // copy_texture usable. Handing back a native HDR texture there fails on
        // every frame ("expected a nonempty BGRA8 desktop texture") whenever the
        // GPU NV12 converter is unavailable, and the viewer sees no picture.
        let sdr_formats: [DXGI_FORMAT; 1] = [DXGI_FORMAT_B8G8R8A8_UNORM];
        let native_formats: [DXGI_FORMAT; 3] = [
            DXGI_FORMAT_B8G8R8A8_UNORM,
            DXGI_FORMAT_R10G10B10A2_UNORM,
            DXGI_FORMAT_R16G16B16A16_FLOAT,
        ];
        let duplication = if let Ok(output5) = output.cast::<IDXGIOutput5>() {
            let sdr = unsafe { output5.DuplicateOutput1(&device, 0, &sdr_formats) };
            match &sdr {
                Ok(_) => eprintln!("[capture] DuplicateOutput1 SDR BGRA8 accepted"),
                Err(error) => eprintln!(
                    "[capture] DuplicateOutput1 SDR BGRA8 rejected: {error} (falling back to the native format list)"
                ),
            }
            let dup = sdr.or_else(|_| {
                // Some drivers refuse a single-format list; accept native HDR.
                let native = unsafe { output5.DuplicateOutput1(&device, 0, &native_formats) };
                match &native {
                    Ok(_) => eprintln!("[capture] DuplicateOutput1 native format list accepted"),
                    Err(error) => eprintln!(
                        "[capture] DuplicateOutput1 native format list rejected: {error} (falling back to DuplicateOutput)"
                    ),
                }
                native
            });
            match dup {
                Ok(dup) => dup,
                Err(_) => {
                    let output1: IDXGIOutput1 = output.cast().at("query IDXGIOutput1")?;
                    unsafe { output1.DuplicateOutput(&device) }.at("DuplicateOutput for monitor")?
                }
            }
        } else {
            eprintln!("[capture] IDXGIOutput5 unavailable; using DuplicateOutput");
            let output1: IDXGIOutput1 = output.cast().at("query IDXGIOutput1")?;
            unsafe { output1.DuplicateOutput(&device) }.at("DuplicateOutput for monitor")?
        };
        let duplication_desc = unsafe { duplication.GetDesc() };
        eprintln!(
            "[capture] duplication: format={} {}x{} rotation={:?}",
            duplication_desc.ModeDesc.Format.0,
            duplication_desc.ModeDesc.Width,
            duplication_desc.ModeDesc.Height,
            duplication_desc.Rotation
        );
        let rotation = duplication_desc.Rotation;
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

    #[allow(clippy::too_many_arguments)]
    fn grab(
        &mut self,
        wait_ms: u32,
        start: Instant,
        seq: u64,
        screen: u8,
        cap_target: Option<(u32, u32, CaptureTarget, bool)>,
        scratch: &mut ScratchPool,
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
        // After the initial frame, ignore empty wakeups where the desktop image
        // itself did not update (including hardware-cursor-only updates when
        // LastPresentTime == 0 && AccumulatedFrames == 0).
        if seq > 0 && info.LastPresentTime == 0 && info.AccumulatedFrames == 0 {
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
            if let Some((max_w, max_h, target, fixed)) = cap_target {
                self.copy_texture_target(
                    &texture, screen, pts_us, seq, max_w, max_h, target, fixed, scratch,
                )
            } else {
                self.copy_texture(&texture, screen, pts_us, seq, scratch)
            }
        })();
        // Unmap and drop the acquired texture before releasing the desktop frame,
        // including when copying failed. ACCESS_LOST takes precedence on release.
        acquired.release().at("ReleaseFrame")?;
        copied.map(Some)
    }

    #[allow(clippy::too_many_arguments)]
    fn copy_texture_target(
        &mut self,
        texture: &ID3D11Texture2D,
        screen: u8,
        pts_us: u64,
        seq: u64,
        max_w: u32,
        max_h: u32,
        target: CaptureTarget,
        fixed: bool,
        scratch: &mut ScratchPool,
    ) -> Result<Frame> {
        let mut desc = D3D11_TEXTURE2D_DESC::default();
        unsafe { texture.GetDesc(&mut desc) };
        let supported_gpu_fmt = matches!(
            desc.Format,
            DXGI_FORMAT_B8G8R8A8_UNORM
                | DXGI_FORMAT_R10G10B10A2_UNORM
                | DXGI_FORMAT_R16G16B16A16_FLOAT
        );
        if let Some(error) = desktop_texture_error(
            desc.Width,
            desc.Height,
            desc.Format,
            supported_gpu_fmt,
            "desktop texture format is not supported for GPU conversion",
        ) {
            return Err(error);
        }

        // For CpuI420 (software encoder fallback) with BGRA8 input, go directly
        // BGRA → I420 to avoid double NV12→I420 conversion.
        let use_gpu_nv12 = target != CaptureTarget::CpuI420 && !self.gpu_nv12_disabled;
        if use_gpu_nv12 {
            let (logical_w, logical_h) =
                rotated_dimensions((desc.Width as usize, desc.Height as usize), self.rotation)?;
            let canvas = frame_layout(logical_w as u32, logical_h as u32, max_w, max_h, fixed);
            let color_space = ColorSpace::for_dimensions(canvas.w, canvas.h);
            let need_rebuild = self.gpu_nv12.as_ref().is_none_or(|c| {
                c.src_size != (desc.Width, desc.Height)
                    || c.canvas != canvas
                    || c.rotation != self.rotation
                    || c.color_space != color_space
            });
            if need_rebuild {
                self.gpu_nv12 = GpuNv12Converter::create(
                    &self.device,
                    &self.context,
                    desc.Width,
                    desc.Height,
                    canvas,
                    self.rotation,
                    color_space,
                );
                if self.gpu_nv12.is_none() {
                    self.gpu_nv12_disabled = true;
                }
            }
            if let Some(conv) = &mut self.gpu_nv12 {
                let maybe = match target {
                    CaptureTarget::D3d11Nv12 => {
                        conv.convert_gpu(&self.context, texture, screen, pts_us, seq)
                    }
                    CaptureTarget::CpuNv12 => {
                        conv.convert_cpu(&self.context, texture, screen, pts_us, seq, scratch)
                    }
                    CaptureTarget::CpuI420 => None,
                };
                if let Some(frame) = maybe {
                    return Ok(frame);
                }
                self.gpu_nv12 = None;
                self.gpu_nv12_disabled = true;
            }
        }

        // CPU fallback: copy BGRA staging texture and convert+scale on persistent pool.
        let bgra = self.copy_texture(texture, screen, pts_us, seq, scratch)?;
        let canvas = frame_layout(bgra.width, bgra.height, max_w, max_h, fixed);
        convert_bgra(bgra, canvas, target, scratch)
    }

    fn copy_texture(
        &mut self,
        texture: &ID3D11Texture2D,
        screen: u8,
        pts_us: u64,
        seq: u64,
        scratch: &mut ScratchPool,
    ) -> Result<Frame> {
        let mut desc = D3D11_TEXTURE2D_DESC::default();
        unsafe { texture.GetDesc(&mut desc) };
        if let Some(error) = desktop_texture_error(
            desc.Width,
            desc.Height,
            desc.Format,
            desc.Format == DXGI_FORMAT_B8G8R8A8_UNORM,
            "desktop texture format is not BGRA8",
        ) {
            return Err(error);
        }
        let source_size = (desc.Width as usize, desc.Height as usize);
        let (width, height) = rotated_dimensions(source_size, self.rotation)?;
        if self
            .staging
            .as_ref()
            .is_none_or(|(w, h, _, _)| (*w, *h) != (desc.Width, desc.Height))
        {
            let staging_desc = D3D11_TEXTURE2D_DESC {
                Usage: D3D11_USAGE_STAGING,
                BindFlags: 0,
                CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                MiscFlags: 0,
                ..desc
            };
            let mut s0 = None;
            let mut s1 = None;
            unsafe {
                self.device
                    .CreateTexture2D(&staging_desc, None, Some(&mut s0))
            }
            .at("create desktop staging texture 0")?;
            unsafe {
                self.device
                    .CreateTexture2D(&staging_desc, None, Some(&mut s1))
            }
            .at("create desktop staging texture 1")?;
            let s0 = s0.ok_or_else(|| CaptureError::message("D3D11 returned no staging texture"))?;
            let s1 = s1.ok_or_else(|| CaptureError::message("D3D11 returned no staging texture"))?;
            self.staging = Some((desc.Width, desc.Height, [s0, s1], 0));
        }
        let (_, _, pair, slot) = self.staging.as_mut().unwrap();
        let idx = *slot;
        *slot = (idx + 1) % 2;
        let staging = &pair[idx];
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
        copy_bgra_into(
            source,
            pitch,
            source_size,
            (width, height),
            self.rotation,
            &mut scratch.bgra,
        );
        Ok(Frame {
            width: width as u32,
            height: height as u32,
            screen,
            pts_us,
            seq,
            color_space: ColorSpace::Bt601,
            color_range: ColorRange::Full,
            data: FrameData::Bgra {
                stride: width * 4,
                pixels: std::mem::take(&mut scratch.bgra),
            },
        })
    }
}

fn frame_layout(sw: u32, sh: u32, max_w: u32, max_h: u32, fixed: bool) -> Canvas {
    if fixed {
        return Canvas::fit(
            sw,
            sh,
            max_w.min(crate::encode::h264::MAX_WIDTH),
            max_h.min(crate::encode::h264::MAX_HEIGHT),
        );
    }
    let (w, h) = fit_even_size(sw, sh, max_w, max_h);
    Canvas { w, h, x: 0, y: 0, cw: w, ch: h }
}

// GDI and DXGI readback share the conversion and reusable plane buffers.
fn convert_bgra(
    bgra: Frame,
    canvas: Canvas,
    target: CaptureTarget,
    scratch: &mut ScratchPool,
) -> Result<Frame> {
    let (w, h) = (canvas.cw, canvas.ch);
    let stride = canvas.w as usize;
    let cs = ColorSpace::for_dimensions(canvas.w, canvas.h);
    let data = match target {
        CaptureTarget::CpuI420 => {
            bgra_to_i420_scaled_into(&bgra, w, h, cs, &mut scratch.y, &mut scratch.u, &mut scratch.v)
                .map_err(|_| CaptureError::message("BGRA to I420 conversion failed"))?;
            canvas.pad_plane(&mut scratch.y, false, false);
            canvas.pad_plane(&mut scratch.u, true, false);
            canvas.pad_plane(&mut scratch.v, true, false);
            FrameData::I420 {
                strides: [stride, stride / 2, stride / 2],
                planes: [
                    std::mem::take(&mut scratch.y),
                    std::mem::take(&mut scratch.u),
                    std::mem::take(&mut scratch.v),
                ],
            }
        }
        CaptureTarget::D3d11Nv12 | CaptureTarget::CpuNv12 => {
            bgra_to_nv12_scaled_into(&bgra, w, h, cs, &mut scratch.y, &mut scratch.uv)
                .map_err(|_| CaptureError::message("BGRA to NV12 conversion failed"))?;
            canvas.pad_plane(&mut scratch.y, false, false);
            canvas.pad_plane(&mut scratch.uv, true, true);
            FrameData::Nv12 {
                y_stride: stride,
                uv_stride: stride,
                y: std::mem::take(&mut scratch.y),
                uv: std::mem::take(&mut scratch.uv),
            }
        }
    };
    if let FrameData::Bgra { pixels, .. } = bgra.data {
        scratch.bgra = pixels;
    }
    Ok(Frame {
        width: canvas.w,
        height: canvas.h,
        screen: bgra.screen,
        pts_us: bgra.pts_us,
        seq: bgra.seq,
        color_space: cs,
        color_range: ColorRange::Limited,
        data,
    })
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

fn copy_bgra_into(
    source: &[u8],
    pitch: usize,
    (src_width, src_height): (usize, usize),
    (width, height): (usize, usize),
    rotation: DXGI_MODE_ROTATION,
    pixels: &mut Vec<u8>,
) {
    let stride = width * 4;
    let total = stride * height;
    if pixels.capacity() < total {
        pixels.clear();
        pixels.reserve_exact(total);
    }
    unsafe {
        pixels.set_len(total);
    }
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
}

fn copy_nv12_planes_into(
    raw: &[u8],
    pitch: usize,
    dst_w: usize,
    dst_h: usize,
    y: &mut Vec<u8>,
    uv: &mut Vec<u8>,
) -> Option<()> {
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

    if y.capacity() < y_bytes {
        y.clear();
        y.reserve_exact(y_bytes);
    }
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

    if uv.capacity() < uv_bytes {
        uv.clear();
        uv.reserve_exact(uv_bytes);
    }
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

    Some(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// DXGI_FORMAT_R8G8B8A8_UNORM (28): a valid non-BGRA format this backend
    /// does not list as supported.
    const RGBA8: DXGI_FORMAT = DXGI_FORMAT(28);

    #[test]
    fn fixed_canvas_h264_roundtrip() {
        use crate::decode::h264::H264Decoder;
        use crate::encode::h264::{Codec, H264Encoder};

        for (w, h, margin) in [(3840, 2160, 192usize), (2560, 1440, 128)] {
            for (sw, sh, target, bar) in [
                (2560, 1600, CaptureTarget::CpuI420, margin),
                (1920, 1080, CaptureTarget::CpuNv12, 0),
            ] {
                let source = Frame {
                    width: sw,
                    height: sh,
                    screen: 0,
                    pts_us: 0,
                    seq: 0,
                    color_space: ColorSpace::Bt709,
                    color_range: ColorRange::Full,
                    data: FrameData::Bgra {
                        stride: sw as usize * 4,
                        pixels: vec![255; (sw * sh * 4) as usize],
                    },
                };
                let layout = frame_layout(sw, sh, w, h, true);
                let mut frame = convert_bgra(source, layout, target, &mut ScratchPool::default()).unwrap();
                assert_eq!((frame.width, frame.height), (w, h));
                let mut enc = H264Encoder::new_with_size(12_000_000, 30, Codec::H264, Some((w, h))).unwrap();
                let mut dec = H264Decoder::new().unwrap();
                let mut decoded = None;
                for seq in 0..12 {
                    frame.seq = seq;
                    frame.pts_us = seq * 33_333;
                    if let Some(unit) = enc.encode(&frame).unwrap() {
                        assert_eq!((unit.width, unit.height), (w, h));
                        decoded = dec.decode_yuv(&unit.annex_b).unwrap();
                        if decoded.is_some() { break; }
                    }
                }
                let decoded = decoded.expect("no decoded H.264 frame");
                assert_eq!((decoded.width, decoded.height), (w, h));
                for row in 0..h as usize {
                    let offset = row * decoded.y_stride as usize;
                    let y = &decoded.data[offset..offset + w as usize];
                    assert_eq!(y.iter().position(|&v| v > 100), Some(bar));
                    assert_eq!(y.iter().rposition(|&v| v > 100), Some(y.len() - 1 - bar));
                    assert!(y[..bar].iter().chain(&y[y.len()-bar..]).all(|&v| v <= 32));
                    assert!(y[bar..y.len()-bar].iter().all(|&v| v >= 200));
                }
                eprintln!("{} {target:?} {sw}x{sh} -> {w}x{h}, black columns per side={bar}, Y edge={} center={}", enc.backend_name(), decoded.data[0], decoded.data[w as usize / 2]);
            }
        }
    }

    #[test]
    fn fixed_canvas_preserves_capped_size_and_pads_chroma() {
        let capped = frame_layout(1920, 1080, 3840, 2160, false);
        assert_eq!((capped.w, capped.h, capped.x, capped.y), (1920, 1080, 0, 0));
        for layout in [Canvas::fit(4, 8, 16, 8), Canvas::fit(16, 4, 16, 8)] {
            for interleaved in [false, true] {
                let sx = if interleaved { 1 } else { 2 };
                let mut plane = vec![40; (layout.cw * layout.ch / sx / 2) as usize];
                layout.pad_plane(&mut plane, true, interleaved);
                for (row, data) in plane.chunks_exact((layout.w / sx) as usize).enumerate() {
                    for (col, &value) in data.iter().enumerate() {
                        let inside = (layout.y..layout.y + layout.ch).contains(&(2 * row as u32))
                            && (layout.x..layout.x + layout.cw).contains(&(sx * col as u32));
                        assert_eq!(value, if inside { 40 } else { 128 });
                    }
                }
            }
        }
    }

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
        let (mut y, mut uv) = (Vec::new(), Vec::new());
        copy_nv12_planes_into(&raw, 6, 4, 4, &mut y, &mut uv).unwrap();
        assert_eq!(
            y,
            vec![1, 2, 3, 4, 11, 12, 13, 14, 21, 22, 23, 24, 31, 32, 33, 34]
        );
        assert_eq!(uv, vec![100, 101, 102, 103, 110, 111, 112, 113]);

        // Tight pitch == dst_w (reuses existing buffers).
        let mut tight = y.clone();
        tight.extend_from_slice(&uv);
        let (mut y2, mut uv2) = (Vec::new(), Vec::new());
        copy_nv12_planes_into(&tight, 4, 4, 4, &mut y2, &mut uv2).unwrap();
        assert_eq!(y2, y);
        assert_eq!(uv2, uv);

        // Rejects truncated input or pitch < dst_w.
        assert!(copy_nv12_planes_into(&tight[..tight.len() - 1], 4, 4, 4, &mut y2, &mut uv2).is_none());
        assert!(copy_nv12_planes_into(&tight, 3, 4, 4, &mut y2, &mut uv2).is_none());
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
            let mut pixels = Vec::new();
            copy_bgra_into(&source, 16, (3, 2), dimensions, rotation, &mut pixels);
            assert_eq!(
                pixels.iter().step_by(4).copied().collect::<Vec<_>>(),
                expected
            );
        }
    }

    #[test]
    fn empty_desktop_texture_is_transient_not_fatal() {
        for (format, supported, operation) in [
            (DXGI_FORMAT_B8G8R8A8_UNORM, true, "desktop texture format is not BGRA8"),
            (DXGI_FORMAT_R10G10B10A2_UNORM, true, "desktop texture format is not supported for GPU conversion"),
            (DXGI_FORMAT_R16G16B16A16_FLOAT, true, "desktop texture format is not supported for GPU conversion"),
            (RGBA8, false, "desktop texture format is not BGRA8"),
        ] {
            for (width, height) in [(0, 0), (0, 1080), (1920, 0)] {
                let error = desktop_texture_error(width, height, format, supported, operation)
                    .expect("an empty texture must be rejected");
                assert!(error.is_transient_desktop_blocked(), "{error}");
                assert!(!error.is_unsupported_format(), "{error}");
                let text = error.to_string();
                assert!(text.contains(&format!("{}x{}", width, height)), "{text}");
                assert!(text.contains(&format!("format={}", format.0)), "{text}");
            }
        }
    }

    #[test]
    fn unsupported_nonempty_format_degrades_without_touching_hdr_formats() {
        for supported_format in [
            DXGI_FORMAT_B8G8R8A8_UNORM,
            DXGI_FORMAT_R10G10B10A2_UNORM,
            DXGI_FORMAT_R16G16B16A16_FLOAT,
        ] {
            assert!(
                desktop_texture_error(1920, 1080, supported_format, true, "unused").is_none(),
                "supported format {:?} must not be rejected",
                supported_format
            );
        }
        for (format, supported, operation) in [
            (RGBA8, false, "desktop texture format is not BGRA8"),
            (DXGI_FORMAT_R10G10B10A2_UNORM, false, "desktop texture format is not supported for GPU conversion"),
        ] {
            let error = desktop_texture_error(1920, 1080, format, supported, operation)
                .expect("unsupported format must be rejected");
            assert!(error.is_unsupported_format(), "{error}");
            assert!(!error.is_transient_desktop_blocked(), "{error}");
            assert_eq!(error.operation, operation);
            let text = error.to_string();
            assert!(text.contains("1920x1080"), "{text}");
            assert!(text.contains(&format!("format={}", format.0)), "{text}");
        }
    }

    #[test]
    fn gdi_fallback_failures_are_recoverable_desktop_states() {
        for operation in [
            "GDI GetDC failed",
            "GDI CreateCompatibleDC failed",
            "GDI CreateCompatibleBitmap failed",
            "GDI BitBlt failed",
            "GDI GetDIBits failed",
            "no monitor available for GDI fallback",
            "empty monitor dimensions for GDI fallback",
        ] {
            let error = CaptureError::desktop_unavailable(operation, GDI_FALLBACK_DETAIL);
            assert!(error.is_transient_desktop_blocked(), "{error}");
            assert!(!error.is_unsupported_format(), "{error}");
            assert!(error.to_string().contains(operation));
        }
    }
}
