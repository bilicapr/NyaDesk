use std::fmt;
use std::time::{Duration, Instant};

use ::windows::Win32::Foundation::{E_ACCESSDENIED, POINT};
use ::windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use ::windows::Win32::Graphics::Direct3D11::{
    D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_MAP_READ,
    D3D11_MAPPED_SUBRESOURCE, D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING,
    D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Texture2D,
};
use ::windows::Win32::Graphics::Dxgi::Common::{
    DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_MODE_ROTATION, DXGI_MODE_ROTATION_IDENTITY,
    DXGI_MODE_ROTATION_ROTATE90, DXGI_MODE_ROTATION_ROTATE180, DXGI_MODE_ROTATION_ROTATE270,
    DXGI_MODE_ROTATION_UNSPECIFIED,
};
use ::windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory1, DXGI_ERROR_ACCESS_DENIED, DXGI_ERROR_ACCESS_LOST,
    DXGI_ERROR_NOT_CURRENTLY_AVAILABLE, DXGI_ERROR_NOT_FOUND, DXGI_ERROR_SESSION_DISCONNECTED,
    DXGI_ERROR_UNSUPPORTED, DXGI_ERROR_WAIT_TIMEOUT, DXGI_OUTDUPL_FRAME_INFO, IDXGIFactory1,
    IDXGIOutput1, IDXGIOutputDuplication,
};
use ::windows::Win32::Graphics::Gdi::{MONITOR_DEFAULTTOPRIMARY, MonitorFromPoint};
use ::windows::core::{Error as WinError, Interface, Result as WinResult};

use crate::frame::{Frame, FrameData};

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

/// DXGI Desktop Duplication for the primary monitor, using one immediate context.
pub struct DesktopCapture {
    pipeline: Option<Pipeline>,
    start: Instant,
    next_seq: u64,
}

impl DesktopCapture {
    pub fn new() -> Result<Self> {
        Ok(Self {
            pipeline: Some(Pipeline::open()?),
            start: Instant::now(),
            next_seq: 0,
        })
    }

    /// Returns `None` on a DXGI wait timeout. Re-enumerates the primary output
    /// once when desktop duplication is lost, keeping the sequence and timebase.
    pub fn next_frame(&mut self, timeout: Duration) -> Result<Option<Frame>> {
        let started = Instant::now();
        for attempt in 0..=1 {
            if self.pipeline.is_none() {
                self.pipeline = Some(Pipeline::open()?);
            }
            // UINT_MAX is INFINITE in DXGI. Keep all waits bounded.
            let wait_ms = timeout
                .saturating_sub(started.elapsed())
                .as_nanos()
                .div_ceil(1_000_000)
                .min(u128::from(u32::MAX - 1)) as u32;
            let result = self
                .pipeline
                .as_mut()
                .unwrap()
                .grab(wait_ms, self.start, self.next_seq);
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

struct Pipeline {
    duplication: IDXGIOutputDuplication,
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    staging: Option<(u32, u32, ID3D11Texture2D)>,
    rotation: DXGI_MODE_ROTATION,
}

impl Pipeline {
    fn open() -> Result<Self> {
        // The primary monitor contains the virtual desktop origin. Matching its
        // HMONITOR avoids accidentally duplicating a secondary GPU/output.
        let primary = unsafe { MonitorFromPoint(POINT { x: 0, y: 0 }, MONITOR_DEFAULTTOPRIMARY) };
        if primary.is_invalid() {
            return Err(CaptureError::message(
                "no primary monitor on this desktop; sign in and unlock Windows",
            ));
        }
        let factory: IDXGIFactory1 = unsafe { CreateDXGIFactory1() }.at("CreateDXGIFactory1")?;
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
                if !desc.AttachedToDesktop.as_bool() || desc.Monitor != primary {
                    continue;
                }
                // The texture is monitor-local. DesktopCoordinates can be DPI
                // virtualized, so use the texture descriptor for physical size.
                let output: IDXGIOutput1 = output.cast().at("query IDXGIOutput1")?;
                let (mut device, mut context) = (None, None);
                unsafe {
                    D3D11CreateDevice(
                        &adapter,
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
                let device =
                    device.ok_or_else(|| CaptureError::message("D3D11 returned no device"))?;
                let context = context
                    .ok_or_else(|| CaptureError::message("D3D11 returned no immediate context"))?;
                let duplication = unsafe { output.DuplicateOutput(&device) }
                    .at("DuplicateOutput for primary monitor")?;
                let rotation = unsafe { duplication.GetDesc() }.Rotation;
                return Ok(Self {
                    duplication,
                    device,
                    context,
                    staging: None,
                    rotation,
                });
            }
        }
        Err(CaptureError::message(
            "no DXGI output for the primary monitor; sign in to an interactive Windows desktop",
        ))
    }

    fn grab(&mut self, wait_ms: u32, start: Instant, seq: u64) -> Result<Option<Frame>> {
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
        let pts_us = start.elapsed().as_micros() as u64;
        let copied = (|| {
            let resource = resource
                .ok_or_else(|| CaptureError::message("DXGI returned no desktop resource"))?;
            let texture = resource
                .cast::<ID3D11Texture2D>()
                .at("query desktop texture")?;
            self.copy_texture(&texture, pts_us, seq)
        })();
        // Unmap and drop the acquired texture before releasing the desktop frame,
        // including when copying failed. ACCESS_LOST takes precedence on release.
        acquired.release().at("ReleaseFrame")?;
        copied.map(Some)
    }

    fn copy_texture(&mut self, texture: &ID3D11Texture2D, pts_us: u64, seq: u64) -> Result<Frame> {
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
            screen: 0,
            pts_us,
            seq,
            data: FrameData::Bgra {
                stride: width * 4,
                pixels,
            },
        })
    }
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

#[cfg(test)]
mod tests {
    use super::*;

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
