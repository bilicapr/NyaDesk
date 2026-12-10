//! Owned, top-down video frames and GPU surface handles. Strides are in bytes.

#[cfg(windows)]
use std::fmt;
#[cfg(windows)]
use std::sync::Arc;

/// Color matrix used for YUV planes and bitstream VUI / wire flags.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum ColorSpace {
    #[default]
    Bt601,
    Bt709,
}

impl ColorSpace {
    /// Recommends BT.709 for HD (>= 1280px wide or >= 720px tall) and BT.601 for SD.
    #[inline]
    pub const fn for_dimensions(width: u32, height: u32) -> Self {
        if width >= 1280 || height >= 720 {
            Self::Bt709
        } else {
            Self::Bt601
        }
    }
}

/// Quantization range for YUV samples.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum ColorRange {
    #[default]
    Limited,
    Full,
}

/// Zero-copy D3D11 NV12 GPU texture owned by the capture ring until encoded.
///
/// The backing `ID3D11Device` MUST have `ID3D11Multithread::SetMultithreadProtected(true)`
/// enabled before sending across threads.
#[cfg(windows)]
#[derive(Clone)]
pub struct D3d11Texture {
    pub device: ::windows::Win32::Graphics::Direct3D11::ID3D11Device,
    pub context: ::windows::Win32::Graphics::Direct3D11::ID3D11DeviceContext,
    pub texture: ::windows::Win32::Graphics::Direct3D11::ID3D11Texture2D,
    pub subresource: u32,
}

#[cfg(windows)]
unsafe impl Send for D3d11Texture {}
#[cfg(windows)]
unsafe impl Sync for D3d11Texture {}

#[cfg(windows)]
impl fmt::Debug for D3d11Texture {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("D3d11Texture")
            .field("subresource", &self.subresource)
            .finish_non_exhaustive()
    }
}

#[cfg(windows)]
impl D3d11Texture {
    /// Copies the GPU NV12 texture back into CPU `y_out`/`uv_out` buffers.
    /// Used only as a safe fallback when a software encoder receives a GPU frame.
    pub fn readback_nv12(
        &self,
        width: u32,
        height: u32,
        y_out: &mut Vec<u8>,
        uv_out: &mut Vec<u8>,
    ) -> std::io::Result<()> {
        use ::windows::Win32::Graphics::Direct3D11::{
            D3D11_CPU_ACCESS_READ, D3D11_MAP_READ, D3D11_MAPPED_SUBRESOURCE, D3D11_TEXTURE2D_DESC,
            D3D11_USAGE_STAGING,
        };
        use std::io::Error;

        let mut desc = D3D11_TEXTURE2D_DESC::default();
        unsafe { self.texture.GetDesc(&mut desc) };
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
        .map_err(|e| Error::other(format!("CreateTexture2D readback staging failed: {e}")))?;
        let staging = staging.ok_or_else(|| Error::other("D3D11 returned no staging texture"))?;
        let context = &self.context;
        let mut map = D3D11_MAPPED_SUBRESOURCE::default();
        unsafe {
            context.CopySubresourceRegion(&staging, 0, 0, 0, 0, &self.texture, self.subresource, None);
            context
                .Map(&staging, 0, D3D11_MAP_READ, 0, Some(&mut map))
                .map_err(|e| Error::other(format!("Map readback staging failed: {e}")))?;
        }
        struct UnmapGuard<'a>(
            &'a ::windows::Win32::Graphics::Direct3D11::ID3D11DeviceContext,
            &'a ::windows::Win32::Graphics::Direct3D11::ID3D11Texture2D,
        );
        impl Drop for UnmapGuard<'_> {
            fn drop(&mut self) {
                unsafe { self.0.Unmap(self.1, 0) };
            }
        }
        let _unmap = UnmapGuard(context, &staging);

        let w = width as usize;
        let h = height as usize;
        let uv_rows = h / 2;
        let pitch = map.RowPitch as usize;
        if map.pData.is_null() || pitch < w {
            return Err(Error::other("invalid mapped NV12 staging texture"));
        }
        let total_rows = h + uv_rows;
        let bytes = pitch
            .checked_mul(total_rows)
            .ok_or_else(|| Error::other("NV12 staging size overflow"))?;
        let raw = unsafe { std::slice::from_raw_parts(map.pData.cast::<u8>(), bytes) };

        let y_bytes = w * h;
        let uv_bytes = w * uv_rows;
        y_out.clear();
        y_out.reserve(y_bytes);
        unsafe {
            let dst = y_out.as_mut_ptr();
            if pitch == w {
                std::ptr::copy_nonoverlapping(raw.as_ptr(), dst, y_bytes);
            } else {
                for row in 0..h {
                    std::ptr::copy_nonoverlapping(raw.as_ptr().add(row * pitch), dst.add(row * w), w);
                }
            }
            y_out.set_len(y_bytes);
        }

        uv_out.clear();
        uv_out.reserve(uv_bytes);
        unsafe {
            let src = raw.as_ptr().add(pitch * h);
            let dst = uv_out.as_mut_ptr();
            if pitch == w {
                std::ptr::copy_nonoverlapping(src, dst, uv_bytes);
            } else {
                for row in 0..uv_rows {
                    std::ptr::copy_nonoverlapping(src.add(row * pitch), dst.add(row * w), w);
                }
            }
            uv_out.set_len(uv_bytes);
        }
        Ok(())
    }
}

#[derive(Debug)]
pub struct Frame {
    pub width: u32,
    pub height: u32,
    /// Index of the captured screen. The primary screen is 0.
    pub screen: u8,
    /// Capture time in microseconds relative to the capture instance's start.
    pub pts_us: u64,
    pub seq: u64,
    pub color_space: ColorSpace,
    pub color_range: ColorRange,
    pub data: FrameData,
}

#[derive(Debug)]
pub enum FrameData {
    Bgra {
        stride: usize,
        pixels: Vec<u8>,
    },
    /// Y, U, V planes. Chroma dimensions are rounded up for odd frame sizes.
    I420 {
        strides: [usize; 3],
        planes: [Vec<u8>; 3],
    },
    /// Y plane + interleaved UV plane (4:2:0), NVENC / D3D11 native format.
    Nv12 {
        y_stride: usize,
        uv_stride: usize,
        y: Vec<u8>,
        uv: Vec<u8>,
    },
    /// Zero-copy GPU NV12 texture on a multithread-protected D3D11 device.
    /// Held in an `Arc` so the capture ring detects in-flight encoder ownership
    /// without blocking (`Arc::strong_count == 1`).
    #[cfg(windows)]
    D3d11Nv12 {
        surface: Arc<D3d11Texture>,
    },
}
