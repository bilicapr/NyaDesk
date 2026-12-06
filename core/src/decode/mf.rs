//! Hardware-first H.264 decoding through the Windows Media Foundation
//! H.264 decoder MFT, using a D3D11 device manager (DXVA). The decoder's
//! NV12 output is read back from a staging texture and converted to RGBA.
//!
//! Any setup failure is reported as an error so the caller can fall back to
//! the software decoder; once created, an MFT decode error is also an error.

use std::ffi::c_void;
use std::mem::size_of;
use std::ptr;
use std::slice;

use windows::core::{GUID, Interface, Result as WResult};
use windows::Win32::Foundation::HMODULE;
use windows::Win32::Graphics::Direct3D::{
    D3D_DRIVER_TYPE_HARDWARE, D3D_FEATURE_LEVEL, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_11_1,
    D3D_FEATURE_LEVEL_10_1,
};
use windows::Win32::Graphics::Direct3D10::ID3D10Multithread;
use windows::Win32::Graphics::Direct3D11::{
    D3D11_BIND_SHADER_RESOURCE, D3D11_CPU_ACCESS_READ, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
    D3D11_CREATE_DEVICE_VIDEO_SUPPORT, D3D11_MAP_READ, D3D11_MAPPED_SUBRESOURCE,
    D3D11_RESOURCE_MISC_SHARED, D3D11_SDK_VERSION, D3D11_TEXTURE2D_DESC, D3D11_USAGE_STAGING,
    D3D11CreateDevice, ID3D11Device, ID3D11DeviceContext, ID3D11Resource, ID3D11Texture2D,
};
use windows::Win32::Graphics::Dxgi::Common::{
    DXGI_FORMAT_NV12, DXGI_SAMPLE_DESC,
};
use windows::Win32::Graphics::Dxgi::{
    IDXGIResource, DXGI_USAGE_RENDER_TARGET_OUTPUT, DXGI_USAGE_SHADER_INPUT,
};
use windows::Win32::Media::MediaFoundation::{
    IMFDXGIBuffer, IMFDXGIDeviceManager, IMFMediaBuffer, IMFMediaType, IMFSample, IMFTransform,
    MF_MT_FRAME_SIZE, MF_MT_INTERLACE_MODE, MF_MT_MAJOR_TYPE, MF_MT_SUBTYPE, CMSH264DecoderMFT, MF_SA_D3D11_AWARE,
    MF_VERSION, MFCreateDXGIDeviceManager, MFCreateMediaType, MFCreateMemoryBuffer, MFCreateSample,
    MFMediaType_Video, MFStartup, MFVideoFormat_H264, MFVideoFormat_NV12, MFVideoInterlace_Progressive,
    MFT_MESSAGE_COMMAND_FLUSH, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, MFT_MESSAGE_NOTIFY_END_OF_STREAM,
    MFT_MESSAGE_NOTIFY_START_OF_STREAM, MFT_MESSAGE_SET_D3D_MANAGER, MFT_OUTPUT_DATA_BUFFER,
    MFT_OUTPUT_STREAM_INFO, MFT_OUTPUT_STREAM_PROVIDES_SAMPLES,
};
use windows::Win32::System::Com::{
    CLSCTX_INPROC_SERVER, CoCreateInstance, CoInitializeEx, CoUninitialize, COINIT_MULTITHREADED,
};
use windows::core::Result as CoreResult;

use crate::decode::h264::DecodedFrame;


fn media_type_h264(width: u32, height: u32) -> CoreResult<IMFMediaType> {
    let media_type = unsafe { MFCreateMediaType()? };
    unsafe {
        media_type.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
        media_type.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_H264)?;
        media_type.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
        media_type.SetUINT64(&MF_MT_FRAME_SIZE, pack_size(width, height))?;
    }
    Ok(media_type)
}

fn media_type_h264_no_size() -> CoreResult<IMFMediaType> {
    let media_type = unsafe { MFCreateMediaType()? };
    unsafe {
        media_type.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
        media_type.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_H264)?;
        media_type.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
    }
    Ok(media_type)
}

fn media_type_nv12(width: u32, height: u32) -> CoreResult<IMFMediaType> {
    let media_type = unsafe { MFCreateMediaType()? };
    unsafe {
        media_type.SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)?;
        media_type.SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_NV12)?;
        media_type.SetUINT32(&MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive.0 as u32)?;
        if width != 0 && height != 0 {
            media_type.SetUINT64(&MF_MT_FRAME_SIZE, pack_size(width, height))?;
        }
    }
    Ok(media_type)
}

fn pack_size(width: u32, height: u32) -> u64 {
    (u64::from(width) << 32) | u64::from(height)
}

pub struct MfDecoder {
    transform: IMFTransform,
    manager: IMFDXGIDeviceManager,
    device: ID3D11Device,
    context: ID3D11DeviceContext,
    staging: Option<ID3D11Texture2D>,
    width: u32,
    height: u32,
    hardware: bool,
    configured: bool,
    negotiated: bool,
    com_initialized: bool,
    timestamp_us: i64,
}

impl MfDecoder {
    pub fn new() -> Result<Self, String> {
        unsafe {
            // Ignore RPC_E_CHANGED_MODE: the calling thread may already be MTA.
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            MFStartup(MF_VERSION, 0).map_err(|error| format!("MFStartup: {error}"))?;

            let feature_levels = [D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1];
            let mut device: Option<ID3D11Device> = None;
            let mut context: Option<ID3D11DeviceContext> = None;
            D3D11CreateDevice(
                None,
                D3D_DRIVER_TYPE_HARDWARE,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
                Some(&feature_levels),
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut context),
            )
            .map_err(|error| format!("D3D11CreateDevice: {error}"))?;
            let device = device.ok_or("no D3D11 device")?;
            let context = context.ok_or("no D3D11 context")?;
            // Media Foundation video MFTs require a multithread-protected
            // device; without this the decoder never produces output.
            match device.cast::<ID3D10Multithread>() {
                Ok(multithread) => {
                    multithread.SetMultithreadProtected(true);
                }
                Err(error) => {
                    return Err(format!("ID3D10Multithread unavailable: {error}"));
                }
            }

            let mut token = 0u32;
            let mut manager: Option<IMFDXGIDeviceManager> = None;
            MFCreateDXGIDeviceManager(&mut token, &mut manager)
                .map_err(|error| format!("MFCreateDXGIDeviceManager: {error}"))?;
            let manager = manager.ok_or("no DXGI device manager")?;
            manager
                .ResetDevice(&device, token)
                .map_err(|error| format!("ResetDevice: {error}"))?;
            let transform: IMFTransform = CoCreateInstance(
                &CMSH264DecoderMFT,
                None,
                CLSCTX_INPROC_SERVER,
            )
            .map_err(|error| format!("create H.264 MFT: {error}"))?;

            let attributes = transform
                .GetAttributes()
                .map_err(|error| format!("MFT attributes: {error}"))?;
            let d3d_aware = attributes
                .GetUINT32(&MF_SA_D3D11_AWARE)
                .map(|value| value != 0)
                .unwrap_or(false);
            if !d3d_aware {
                return Err("H.264 MFT does not support D3D11".into());
            }
            transform
                .ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, manager.as_raw() as usize)
                .map_err(|error| format!("set D3D manager: {error}"))?;

            Ok(Self {
                transform,
                manager,
                device,
                context,
                staging: None,
                width: 0,
                height: 0,
                hardware: true,
                configured: false,
                negotiated: false,
                com_initialized: true,
                timestamp_us: 0,
            })
        }
    }

    pub fn is_hardware(&self) -> bool {
        self.hardware
    }

    pub fn decode(&mut self, annex_b: &[u8], width: u32, height: u32) -> Result<Option<DecodedFrame>, String> {
        if annex_b.is_empty() || annex_b.len() > i32::MAX as usize {
            return Err("invalid Annex-B packet length".into());
        }
        if width == 0 || height == 0 {
            return Err("hardware decode requires the frame size".into());
        }
        if self.width != width || self.height != height {
            self.configure(width, height)?;
        }
        self.decode_inner(annex_b)
    }

    fn configure(&mut self, width: u32, height: u32) -> Result<(), String> {
        unsafe {
            let input = media_type_h264(width, height).map_err(|e| e.to_string())?;
            self.transform
                .SetInputType(0, &input, 0)
                .map_err(|error| format!("SetInputType: {error}"))?;
            // Use the decoder's own offered type (it carries the D3D11
            // attributes the surfaces are allocated with); only force the
            // NV12 subtype when the offer names something else.
            let offered = self
                .transform
                .GetOutputAvailableType(0, 0)
                .map_err(|e| format!("GetOutputAvailableType: {e}"))?;
            let subtype = offered.GetGUID(&MF_MT_SUBTYPE).unwrap_or_default();
            if subtype != MFVideoFormat_NV12 {
                offered
                    .SetGUID(&MF_MT_SUBTYPE, &MFVideoFormat_NV12)
                    .map_err(|e| format!("force NV12: {e}"))?;
            }
            self.transform
                .SetOutputType(0, &offered, 0)
                .map_err(|error| format!("SetOutputType(offered): {error}"))?;
            self.negotiated = true;
            self.width = width;
            self.height = height;
        }
        Ok(())
    }

    /// Re-negotiates the output type after the decoder parsed the first SPS.
    fn negotiate_output(&mut self) -> Result<(), String> {
        unsafe {
            for index in 0..8 {
                let Ok(kind) = self.transform.GetOutputAvailableType(0, index) else {
                    break;
                };
                let Ok(subtype) = kind.GetGUID(&MF_MT_SUBTYPE) else {
                    continue;
                };
                if subtype != MFVideoFormat_NV12 {
                    continue;
                }
                if let Ok(size) = kind.GetUINT64(&MF_MT_FRAME_SIZE) {
                    self.width = (size >> 32) as u32;
                    self.height = (size & 0xffff_ffff) as u32;
                }
                if self.transform.SetOutputType(0, &kind, 0).is_ok() {
                    self.negotiated = true;
                    return Ok(());
                }
            }
            Err("no acceptable NV12 output type".into())
        }
    }

    /// Feeds one Annex-B access unit and returns a decoded RGBA frame when the
    /// decoder produced one.
    fn decode_inner(&mut self, annex_b: &[u8]) -> Result<Option<DecodedFrame>, String> {
        if !self.configured {
            self.configured = true;
            unsafe {
                self.transform
                    .ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0)
                    .map_err(|error| format!("begin streaming: {error}"))?;
                self.transform
                    .ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0)
                    .map_err(|error| format!("start of stream: {error}"))?;
            }
        }
        unsafe {
            let size = u32::try_from(annex_b.len()).map_err(|_| "access unit too large")?;
            let buffer = MFCreateMemoryBuffer(size).map_err(|e| e.to_string())?;
            let mut data: *mut u8 = ptr::null_mut();
            let mut max_len = 0u32;
            buffer
                .Lock(&mut data, Some(&mut max_len), None)
                .map_err(|e| format!("lock input: {e}"))?;
            ptr::copy_nonoverlapping(annex_b.as_ptr(), data, annex_b.len());
            buffer.Unlock().map_err(|e| format!("unlock input: {e}"))?;
            buffer
                .SetCurrentLength(size)
                .map_err(|e| format!("input length: {e}"))?;

            let sample = MFCreateSample().map_err(|e| e.to_string())?;
            sample.AddBuffer(&buffer).map_err(|e| format!("AddBuffer: {e}"))?;
            sample
                .SetSampleTime(self.timestamp_us * 10)
                .map_err(|e| format!("SetSampleTime: {e}"))?;
            sample
                .SetSampleDuration(333_333)
                .map_err(|e| format!("SetSampleDuration: {e}"))?;
            self.timestamp_us += 33_333;

            self.transform
                .ProcessInput(0, &sample, 0)
                .map_err(|e| format!("ProcessInput: {e}"))?;

            self.drain(&sample)
        }
    }

    fn drain(&mut self, input: &IMFSample) -> Result<Option<DecodedFrame>, String> {
        let info = unsafe {
            self.transform
                .GetOutputStreamInfo(0)
                .map_err(|e| format!("GetOutputStreamInfo: {e}"))?
        };
        let provides = info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES.0 as u32 != 0;
        let mut negotiations = 0;
        let mut resends = 0;
        for _ in 0..16 {
            let mut output = MFT_OUTPUT_DATA_BUFFER::default();
            let mut _allocated: Option<IMFSample> = None;
            if !provides {
                unsafe {
                    let buffer = MFCreateMemoryBuffer(info.cbSize)
                        .map_err(|e| format!("create output buffer: {e}"))?;
                    let sample =
                        MFCreateSample().map_err(|e| format!("create output sample: {e}"))?;
                    sample
                        .AddBuffer(&buffer)
                        .map_err(|e| format!("output AddBuffer: {e}"))?;
                    output.pSample = std::mem::ManuallyDrop::new(Some(sample));
                }
            }
            let mut status = 0u32;
            let result = unsafe {
                self.transform
                    .ProcessOutput(0, std::slice::from_mut(&mut output), &mut status)
            };
            if let Err(error) = result {
                let code = error.code().0 as u32;
                match code {
                    // MF_E_TRANSFORM_STREAM_CHANGE / TYPE_NOT_SET
                    0xC00D6D72 | 0xC00D6D60 => {
                        negotiations += 1;
                        if negotiations > 4 {
                            return Err("decoder kept renegotiating its output".into());
                        }
                        self.negotiate_output()?;
                        continue;
                    }
                    // MF_E_TRANSFORM_NEED_MORE_INPUT
                    0xC00D6D76 | 0xC00D6D74 => return Ok(None),
                    _ => return Err(format!("ProcessOutput: {error}")),
                }
            }
            let sample = unsafe { std::mem::ManuallyDrop::take(&mut output.pSample) };
            let _events = unsafe { std::mem::ManuallyDrop::take(&mut output.pEvents) };
            let Some(sample) = sample else {
                return Ok(None);
            };
            return self.readback(&sample).map(Some);
        }
        Ok(None)
    }

    fn readback(&mut self, sample: &IMFSample) -> Result<DecodedFrame, String> {
        unsafe {
            let buffer = sample.GetBufferByIndex(0).map_err(|e| format!("GetBufferByIndex: {e}"))?;
            if buffer.cast::<IMFDXGIBuffer>().is_ok() {
                self.hardware = true;
            }
            let dxgi: IMFDXGIBuffer = buffer.cast().map_err(|e| format!("to IMFDXGIBuffer: {e}"))?;
            let mut resource: *mut c_void = ptr::null_mut();
            dxgi.GetResource(&ID3D11Texture2D::IID, &mut resource)
                .map_err(|e| format!("GetResource: {e}"))?;
            if resource.is_null() {
                return Err("empty DXGI texture".into());
            }
            let texture = ID3D11Texture2D::from_raw(resource);
            let mut desc = D3D11_TEXTURE2D_DESC::default();
            texture.GetDesc(&mut desc);

            let staging = match &self.staging {
                Some(staging) if staging_desc_matches(staging, &desc) => staging.clone(),
                _ => {
                    let staging_desc = D3D11_TEXTURE2D_DESC {
                        Width: desc.Width,
                        Height: desc.Height,
                        MipLevels: 1,
                        ArraySize: 1,
                        Format: desc.Format,
                        SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                        Usage: D3D11_USAGE_STAGING,
                        BindFlags: 0,
                        CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                        MiscFlags: 0,
                    };
                    let mut staging: Option<ID3D11Texture2D> = None;
                    self.device
                        .CreateTexture2D(&staging_desc, None, Some(&mut staging))
                        .map_err(|e| format!("CreateTexture2D: {e}"))?;
                    let staging = staging.ok_or("no staging texture")?;
                    self.staging = Some(staging.clone());
                    staging
                }
            };
            self.context.CopyResource(
                Some(&staging.cast::<ID3D11Resource>().map_err(|e| e.to_string())?),
                Some(&texture.cast::<ID3D11Resource>().map_err(|e| e.to_string())?),
            );
            let mut mapped = D3D11_MAPPED_SUBRESOURCE::default();
            self.context
                .Map(
                    Some(&staging.cast::<ID3D11Resource>().map_err(|e| e.to_string())?),
                    0,
                    D3D11_MAP_READ,
                    0,
                    Some(&mut mapped),
                )
                .map_err(|e| format!("Map: {e}"))?;
            let width = managed_width(&desc);
            let height = desc.Height;
            let row_pitch = mapped.RowPitch as usize;
            let y_plane = slice::from_raw_parts(mapped.pData.cast::<u8>(), row_pitch * height as usize);
            let uv_plane = slice::from_raw_parts(
                mapped.pData.cast::<u8>().add(row_pitch * height as usize),
                row_pitch * (height as usize / 2),
            );
            let frame = nv12_to_rgba(width, height, y_plane, uv_plane, row_pitch);
            self.context
                .Unmap(Some(&staging.cast::<ID3D11Resource>().map_err(|e| e.to_string())?), 0);
            Ok(frame)
        }
    }
}

impl Drop for MfDecoder {
    fn drop(&mut self) {
        unsafe {
            let _ = self
                .transform
                .ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
            let _ = self.transform.ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
            if self.com_initialized {
                CoUninitialize();
            }
        }
    }
}

fn staging_desc_matches(texture: &ID3D11Texture2D, desc: &D3D11_TEXTURE2D_DESC) -> bool {
    let mut existing = D3D11_TEXTURE2D_DESC::default();
    unsafe { texture.GetDesc(&mut existing) };
    existing.Width == desc.Width && existing.Height == desc.Height && existing.Format == desc.Format
}

fn managed_width(desc: &D3D11_TEXTURE2D_DESC) -> u32 {
    desc.Width.max(2) & !1
}

fn nv12_to_rgba(
    width: u32,
    height: u32,
    y_plane: &[u8],
    uv_plane: &[u8],
    pitch: usize,
) -> DecodedFrame {
    let w = width as usize;
    let h = height as usize;
    let mut rgba = vec![255u8; w * h * 4];
    for row in 0..h {
        let y_row = &y_plane[row * pitch..row * pitch + w];
        let uv_row = &uv_plane[(row / 2) * pitch..(row / 2) * pitch + w];
        for col in 0..w {
            let yy = i32::from(y_row[col]) - 16;
            let u = i32::from(uv_row[(col / 2) * 2]) - 128;
            let v = i32::from(uv_row[(col / 2) * 2 + 1]) - 128;
            let c = (yy.max(0) * 298 + 128) >> 8;
            let r = (c + ((409 * v) >> 8)).clamp(0, 255) as u8;
            let g = (c - ((100 * u + 208 * v) >> 8)).clamp(0, 255) as u8;
            let b = (c + ((516 * u) >> 8)).clamp(0, 255) as u8;
            let i = (row * w + col) * 4;
            rgba[i] = r;
            rgba[i + 1] = g;
            rgba[i + 2] = b;
        }
    }
    DecodedFrame {
        rgba,
        width,
        height,
        stride: (w * 4) as u32,
    }
}

