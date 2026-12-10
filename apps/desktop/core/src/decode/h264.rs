use std::io::{Error, ErrorKind, Result};
use std::ptr;
use std::sync::Mutex;

use openh264::decoder::Decoder;
use openh264::formats::YUVSource;
use openh264_sys2::{dsFramePending, dsNoParamSets, dsRefLost};

/// Global lock-guarded pool for decoded YUV/RGBA frame buffers so steady-state
/// decoding avoids per-frame OS virtual-memory allocations and page faults.
const POOL_MAX_BUFFERS: usize = 4;
const POOL_MIN_BYTES: usize = 64 * 1024;
static FRAME_BUFFER_POOL: Mutex<Vec<Vec<u8>>> = Mutex::new(Vec::new());

/// Acquires a buffer with exact capacity `len` (length = 0) from the pool when
/// available, avoiding OS allocation churn at constant resolution.
pub fn acquire_frame_buffer(len: usize) -> Vec<u8> {
    if len >= POOL_MIN_BYTES {
        if let Ok(mut pool) = FRAME_BUFFER_POOL.lock() {
            if let Some(idx) = pool.iter().position(|b| b.capacity() == len) {
                let mut buf = pool.swap_remove(idx);
                buf.clear();
                return buf;
            }
        }
    }
    Vec::with_capacity(len)
}

/// Returns a previously allocated frame buffer to the pool for reuse.
pub fn release_frame_buffer(mut buf: Vec<u8>) {
    let cap = buf.capacity();
    if cap < POOL_MIN_BYTES {
        return;
    }
    buf.clear();
    if let Ok(mut pool) = FRAME_BUFFER_POOL.lock() {
        if pool.len() >= POOL_MAX_BUFFERS {
            // Evict the oldest mismatched buffer (or slot 0) so resolution
            // changes do not pin stale-sized buffers.
            if let Some(idx) = pool.iter().position(|b| b.capacity() != cap) {
                pool.swap_remove(idx);
            } else {
                return;
            }
        }
        pool.push(buf);
    }
}

/// Explicit video codec identifier matching the 30-byte video header `flags`
/// bits 3..4 (`(flags & 0x18) >> 3`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum CodecHint {
    Auto = 0,
    H264 = 1,
    Hevc = 2,
    Av1 = 3,
}

impl CodecHint {
    pub fn from_u32(v: u32) -> Self {
        match v {
            1 => Self::H264,
            2 => Self::Hevc,
            3 => Self::Av1,
            _ => Self::Auto,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum ColorMatrix {
    Bt601 = 0,
    Bt709 = 1,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum ColorRange {
    Limited = 0,
    Full = 1,
}

/// Error classification used by FFI to distinguish fatal decoder initialization
/// failures from recoverable mid-stream packet corruption.
#[derive(Debug)]
pub enum DecodeError {
    /// Decoder could not open/initialize (eligible for H.264 software fallback).
    InitFailed(String),
    /// Mid-stream packet corruption / missing reference / unsupported transient
    /// state: keep the active decoder alive and let the caller request an IDR.
    Recoverable(String),
    /// Invalid caller input (empty packet, null pointer, etc.).
    InvalidInput(String),
}

impl std::fmt::Display for DecodeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InitFailed(m) | Self::Recoverable(m) | Self::InvalidInput(m) => f.write_str(m),
        }
    }
}

pub struct H264Decoder(Decoder);

#[derive(Debug)]
pub struct DecodedFrame {
    pub rgba: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub stride: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u32)]
pub enum YuvFormat {
    Nv12 = 1,
    I420 = 2,
    P010 = 3,
    Yuv444 = 4,
    D3d11Rgba = 5,
}

/// Optional GPU zero-copy texture lease (Windows D3D11VA -> WGL_NV_DX_interop2).
pub struct GpuFrameLease {
    pub d3d11_device: *mut std::ffi::c_void,
    pub d3d11_texture: *mut std::ffi::c_void,
    pub d3d11_slice: u32,
    /// Opaque Rust-owned drop guard (boxed trait object keeping the texture alive).
    pub owner: *mut std::ffi::c_void,
}

impl std::fmt::Debug for GpuFrameLease {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("GpuFrameLease")
            .field("d3d11_device", &self.d3d11_device)
            .field("d3d11_texture", &self.d3d11_texture)
            .field("d3d11_slice", &self.d3d11_slice)
            .finish()
    }
}

#[derive(Debug)]
pub struct DecodedYuvFrame {
    pub data: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub y_stride: u32,
    pub uv_stride: u32,
    pub format: YuvFormat,
    pub uv_offset: u32,
    pub v_offset: u32,
    pub color_matrix: ColorMatrix,
    pub color_range: ColorRange,
    pub gpu_lease: Option<GpuFrameLease>,
}

impl H264Decoder {
    pub fn new() -> Result<Self> {
        Decoder::new().map(Self).map_err(Error::other)
    }

    pub fn flush(&mut self) {
        // Re-creating OpenH264 decoder is fast and guarantees a clean DPB.
        if let Ok(fresh) = Decoder::new() {
            self.0 = fresh;
        }
    }

    /// Decodes an Annex-B access unit directly to packed I420 (zero CPU RGB math,
    /// pooled allocation without redundant zero-initialization).
    pub fn decode_yuv(&mut self, annex_b: &[u8]) -> Result<Option<DecodedYuvFrame>> {
        if annex_b.is_empty() || annex_b.len() > i32::MAX as usize {
            return Err(Error::new(
                ErrorKind::InvalidInput,
                "invalid Annex-B packet length",
            ));
        }
        let picture = match self.0.decode(annex_b) {
            Ok(Some(picture)) => picture,
            Ok(None) => return Ok(None),
            Err(error) => {
                let state = error.native_code();
                let pending_or_missing = i64::from(dsFramePending | dsRefLost | dsNoParamSets);
                if state != 0 && state & !pending_or_missing == 0 {
                    return Ok(None);
                }
                return Err(Error::new(ErrorKind::InvalidData, error));
            }
        };
        let (width, height) = picture.dimensions();
        if width == 0 || height == 0 {
            return Err(Error::new(ErrorKind::InvalidData, "invalid decoded dimensions"));
        }
        let (ys, us, vs) = picture.strides();
        let cw = width.div_ceil(2);
        let ch = height.div_ceil(2);
        let y_bytes = width
            .checked_mul(height)
            .ok_or_else(|| Error::new(ErrorKind::InvalidData, "I420 Y plane overflows"))?;
        let uv_bytes = cw
            .checked_mul(ch)
            .ok_or_else(|| Error::new(ErrorKind::InvalidData, "I420 UV plane overflows"))?;
        let total = uv_bytes
            .checked_mul(2)
            .and_then(|uv| y_bytes.checked_add(uv))
            .ok_or_else(|| Error::new(ErrorKind::InvalidData, "I420 size overflows"))?;
        let src_y = picture.y();
        let src_u = picture.u();
        let src_v = picture.v();
        if ys < width
            || us < cw
            || vs < cw
            || src_y.len() < (height - 1) * ys + width
            || src_u.len() < (ch - 1) * us + cw
            || src_v.len() < (ch - 1) * vs + cw
        {
            return Err(Error::new(ErrorKind::InvalidData, "truncated OpenH264 YUV planes"));
        }

        let mut data = acquire_frame_buffer(total);
        let u_off = y_bytes;
        let v_off = y_bytes + uv_bytes;
        unsafe {
            let dst = data.as_mut_ptr();
            if ys == width {
                ptr::copy_nonoverlapping(src_y.as_ptr(), dst, y_bytes);
            } else {
                for row in 0..height {
                    ptr::copy_nonoverlapping(
                        src_y.as_ptr().add(row * ys),
                        dst.add(row * width),
                        width,
                    );
                }
            }
            let u_dst = dst.add(u_off);
            let v_dst = dst.add(v_off);
            if us == cw && vs == cw {
                ptr::copy_nonoverlapping(src_u.as_ptr(), u_dst, uv_bytes);
                ptr::copy_nonoverlapping(src_v.as_ptr(), v_dst, uv_bytes);
            } else {
                for row in 0..ch {
                    ptr::copy_nonoverlapping(
                        src_u.as_ptr().add(row * us),
                        u_dst.add(row * cw),
                        cw,
                    );
                    ptr::copy_nonoverlapping(
                        src_v.as_ptr().add(row * vs),
                        v_dst.add(row * cw),
                        cw,
                    );
                }
            }
            // SAFETY: every byte in `[0..total)` has been initialized above.
            data.set_len(total);
        }
        Ok(Some(DecodedYuvFrame {
            data,
            width: width as u32,
            height: height as u32,
            y_stride: width as u32,
            uv_stride: cw as u32,
            format: YuvFormat::I420,
            uv_offset: u_off as u32,
            v_offset: v_off as u32,
            color_matrix: ColorMatrix::Bt601,
            color_range: ColorRange::Limited,
            gpu_lease: None,
        }))
    }

    /// Decodes an Annex-B access unit or a complete parameter-set packet.
    /// Callers must propagate the protocol timestamp separately.
    pub fn decode(&mut self, annex_b: &[u8]) -> Result<Option<DecodedFrame>> {
        if annex_b.is_empty() || annex_b.len() > i32::MAX as usize {
            return Err(Error::new(
                ErrorKind::InvalidInput,
                "invalid Annex-B packet length",
            ));
        }
        let picture = match self.0.decode(annex_b) {
            Ok(Some(picture)) => picture,
            Ok(None) => return Ok(None),
            Err(error) => {
                // Decoder::decode exposes DECODING_STATE through native_code().
                let state = error.native_code();
                let pending_or_missing = i64::from(dsFramePending | dsRefLost | dsNoParamSets);
                if state != 0 && state & !pending_or_missing == 0 {
                    return Ok(None);
                }
                return Err(Error::new(ErrorKind::InvalidData, error));
            }
        };
        let (width, height) = picture.dimensions();
        let stride = u32::try_from(width).ok().and_then(|w| w.checked_mul(4));
        let layout = stride
            .zip(u32::try_from(height).ok())
            .filter(|&(stride, height)| stride > 0 && height > 0);
        let (stride, height) = layout
            .ok_or_else(|| Error::new(ErrorKind::InvalidData, "invalid decoded dimensions"))?;
        let len = (stride as usize)
            .checked_mul(height as usize)
            .ok_or_else(|| Error::new(ErrorKind::InvalidData, "decoded image size overflows"))?;
        let mut rgba = acquire_frame_buffer(len);
        if rgba.capacity() < len {
            rgba.try_reserve_exact(len).map_err(Error::other)?;
        }
        rgba.resize(len, 0);
        picture.write_rgba8(&mut rgba);
        Ok(Some(DecodedFrame {
            rgba,
            width: width as u32,
            height,
            stride,
        }))
    }
}
