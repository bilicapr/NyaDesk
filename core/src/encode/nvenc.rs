//! NVIDIA NVENC hardware H.264 encoder (Windows, dynamic nvEncodeAPI load).
//! Input frames are NV12 written into a system-memory NVENC buffer; no CUDA
//! runtime is required, only the D3D11 device NVENC is opened against.

use std::ffi::{CStr, c_char, c_void};
use std::io::{Error, ErrorKind, Result};
use std::ptr;

use kodecs_nvenc::sys::nvEncodeAPI::*;
use windows::Win32::Foundation::HMODULE;
use windows::Win32::Graphics::Direct3D::{
    D3D_DRIVER_TYPE_UNKNOWN, D3D_FEATURE_LEVEL_10_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_11_1,
};
use windows::Win32::Graphics::Direct3D11::{
    D3D11_CREATE_DEVICE_BGRA_SUPPORT, D3D11_SDK_VERSION, D3D11CreateDevice, ID3D11Device,
};
use windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory1, IDXGIAdapter, IDXGIAdapter1, IDXGIFactory1,
};
use windows::core::Interface;

use crate::encode::h264::Codec;
use crate::frame::{Frame, FrameData};

const BITSTREAM_BUFFER_BYTES: u32 = 16 << 20;

pub struct NvencEncoder {
    _library: libloading::Library,
    api: NV_ENCODE_API_FUNCTION_LIST,
    device: ID3D11Device,
    encoder: *mut c_void,
    input: *mut c_void,
    bitstream: *mut c_void,
    width: u32,
    height: u32,
    fps: u32,
    bitrate_bps: u32,
    codec: Codec,
    frame_index: u32,
    force_idr: bool,
}

unsafe impl Send for NvencEncoder {}

#[derive(Debug)]
pub struct NvencUnit {
    pub annex_b: Vec<u8>,
    pub keyframe: bool,
}

impl NvencEncoder {
    pub fn new(bitrate_bps: u32, fps: u32, codec: Codec) -> Result<Self> {
        let library = unsafe { libloading::Library::new("nvEncodeAPI64.dll") }
            .or_else(|_| unsafe { libloading::Library::new("nvEncodeAPI.dll") })
            .map_err(|error| other(format!("load nvEncodeAPI: {error}")))?;
        let create_instance: libloading::Symbol<
            unsafe extern "C" fn(*mut NV_ENCODE_API_FUNCTION_LIST) -> NVENCSTATUS,
        > = unsafe { library.get(b"NvEncodeAPICreateInstance\0") }
            .map_err(|error| other(format!("NvEncodeAPICreateInstance missing: {error}")))?;
        let mut api = NV_ENCODE_API_FUNCTION_LIST {
            version: NV_ENCODE_API_FUNCTION_LIST_VER,
            ..Default::default()
        };
        let status = unsafe { create_instance(&mut api) };
        if status != NVENCSTATUS::NV_ENC_SUCCESS {
            return Err(other(format!("NvEncodeAPICreateInstance failed: {status:?}")));
        }

        let feature_levels = [
            D3D_FEATURE_LEVEL_11_1,
            D3D_FEATURE_LEVEL_11_0,
            D3D_FEATURE_LEVEL_10_1,
        ];
        // Hybrid laptops may default to the iGPU, which NVENC rejects with
        // NV_ENC_ERR_NO_ENCODE_DEVICE; pick the NVIDIA adapter explicitly.
        let factory: IDXGIFactory1 = unsafe { CreateDXGIFactory1() }
            .map_err(|error| other(format!("CreateDXGIFactory1: {error}")))?;
        let mut adapters: Vec<(u32, IDXGIAdapter1)> = Vec::new();
        let mut index = 0u32;
        while let Ok(adapter) = unsafe { factory.EnumAdapters1(index) } {
            if let Ok(desc) = unsafe { adapter.GetDesc1() } {
                adapters.push((desc.VendorId, adapter));
            }
            index += 1;
        }
        adapters.sort_by_key(|(vendor, _)| u32::from(*vendor != 0x10DE));

        let mut opened: Option<(ID3D11Device, *mut c_void)> = None;
        let mut last_error = String::from("no D3D11 adapter found");
        for (vendor, adapter) in &adapters {
            let mut device: Option<ID3D11Device> = None;
            let Ok(base_adapter) = adapter.cast::<IDXGIAdapter>() else {
                continue;
            };
            let created = unsafe {
                D3D11CreateDevice(
                    Some(&base_adapter),
                    D3D_DRIVER_TYPE_UNKNOWN,
                    HMODULE::default(),
                    D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                    Some(&feature_levels),
                    D3D11_SDK_VERSION,
                    Some(&mut device),
                    None,
                    None,
                )
            };
            if created.is_err() {
                continue;
            }
            let Some(device) = device else { continue };
            let mut session = NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS {
                version: NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER,
                deviceType: NV_ENC_DEVICE_TYPE::NV_ENC_DEVICE_TYPE_DIRECTX,
                device: device.as_raw().cast::<c_void>(),
                apiVersion: NVENCAPI_VERSION,
                ..Default::default()
            };
            let mut encoder: *mut c_void = ptr::null_mut();
            let open = api
                .nvEncOpenEncodeSessionEx
                .ok_or_else(|| other("nvEncOpenEncodeSessionEx missing"))?;
            let status = unsafe { open(&mut session, &mut encoder) };
            if status == NVENCSTATUS::NV_ENC_SUCCESS && !encoder.is_null() {
                opened = Some((device, encoder));
                break;
            }
            last_error = format!("vendor {vendor:#x}: open NVENC session failed: {status:?}");
        }
        let Some((device, encoder)) = opened else {
            return Err(other(last_error));
        };

        Ok(Self {
            _library: library,
            api,
            device,
            encoder,
            input: ptr::null_mut(),
            bitstream: ptr::null_mut(),
            width: 0,
            height: 0,
            fps,
            bitrate_bps,
            codec,
            frame_index: 0,
            force_idr: false,
        })
    }

    pub fn force_intra_frame(&mut self) {
        self.force_idr = true;
    }

    fn last_error(&self) -> String {
        unsafe {
            let Some(get) = self.api.nvEncGetLastErrorString else {
                return String::new();
            };
            let pointer = get(self.encoder);
            if pointer.is_null() {
                return String::new();
            }
            CStr::from_ptr(pointer as *const c_char)
                .to_string_lossy()
                .into_owned()
        }
    }

    fn check(&self, status: NVENCSTATUS, what: &str) -> Result<()> {
        if status == NVENCSTATUS::NV_ENC_SUCCESS {
            return Ok(());
        }
        let detail = self.last_error();
        Err(other(if detail.is_empty() {
            format!("{what} failed: {status:?}")
        } else {
            format!("{what} failed: {status:?} ({detail})")
        }))
    }

    fn initialize(&mut self, width: u32, height: u32) -> Result<()> {
        // Build the encoder configuration ourselves instead of asking the
        // driver for a preset: on this driver generation the preset query
        // rejects every GUID with NV_ENC_ERR_UNSUPPORTED_PARAM.
        let (encode_guid, profile_guid) = match self.codec {
            Codec::H264 => (NV_ENC_CODEC_H264_GUID, NV_ENC_H264_PROFILE_HIGH_GUID),
            Codec::Hevc => (NV_ENC_CODEC_HEVC_GUID, NV_ENC_HEVC_PROFILE_MAIN_GUID),
        };
        let mut config = NV_ENC_CONFIG {
            version: NV_ENC_CONFIG_VER,
            ..Default::default()
        };
        config.profileGUID = profile_guid;
        config.gopLength = self.fps.saturating_mul(2).max(2);
        config.frameIntervalP = 1; // no B-frames, low latency
        config.rcParams.version = NV_ENC_RC_PARAMS_VER;
        config.rcParams.rateControlMode = NV_ENC_PARAMS_RC_MODE::NV_ENC_PARAMS_RC_CBR;
        config.rcParams.averageBitRate = self.bitrate_bps;
        config.rcParams.maxBitRate = self
            .bitrate_bps
            .saturating_add(self.bitrate_bps / 2);
        config.rcParams.vbvBufferSize = self.bitrate_bps / 2;
        config.rcParams.lowDelayKeyFrameScale = 1;
        unsafe {
            // 4:2:0; a zeroed codec config means chromaFormatIDC = 0, which
            // NVENC rejects as an unsupported color format.
            match self.codec {
                Codec::H264 => config.encodeCodecConfig.h264Config.chromaFormatIDC = 1,
                Codec::Hevc => config.encodeCodecConfig.hevcConfig.set_chromaFormatIDC(1),
            }
        }

        let mut params = NV_ENC_INITIALIZE_PARAMS {
            version: NV_ENC_INITIALIZE_PARAMS_VER,
            encodeGUID: encode_guid,
            presetGUID: NV_ENC_PRESET_P4_GUID,
            encodeWidth: width,
            encodeHeight: height,
            darWidth: width,
            darHeight: height,
            frameRateNum: self.fps,
            frameRateDen: 1,
            enableEncodeAsync: 0,
            enablePTD: 1,
            tuningInfo: NV_ENC_TUNING_INFO::NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY,
            bufferFormat: NV_ENC_BUFFER_FORMAT::NV_ENC_BUFFER_FORMAT_NV12,
            encodeConfig: &mut config,
            ..Default::default()
        };
        let init = self
            .api
            .nvEncInitializeEncoder
            .ok_or_else(|| other("nvEncInitializeEncoder missing"))?;
        let status = unsafe { init(self.encoder, &mut params) };
        self.check(status, "nvEncInitializeEncoder")?;

        let create_input = self
            .api
            .nvEncCreateInputBuffer
            .ok_or_else(|| other("nvEncCreateInputBuffer missing"))?;
        let mut input = NV_ENC_CREATE_INPUT_BUFFER {
            version: NV_ENC_CREATE_INPUT_BUFFER_VER,
            width,
            height,
            memoryHeap: NV_ENC_MEMORY_HEAP::NV_ENC_MEMORY_HEAP_SYSMEM_CACHED,
            bufferFmt: NV_ENC_BUFFER_FORMAT::NV_ENC_BUFFER_FORMAT_NV12,
            ..Default::default()
        };
        let status = unsafe { create_input(self.encoder, &mut input) };
        self.check(status, "nvEncCreateInputBuffer")?;
        if input.inputBuffer.is_null() {
            return Err(other("NVENC returned no input buffer"));
        }
        self.input = input.inputBuffer;

        let create_bitstream = self
            .api
            .nvEncCreateBitstreamBuffer
            .ok_or_else(|| other("nvEncCreateBitstreamBuffer missing"))?;
        let mut bitstream = NV_ENC_CREATE_BITSTREAM_BUFFER {
            version: NV_ENC_CREATE_BITSTREAM_BUFFER_VER,
            size: BITSTREAM_BUFFER_BYTES,
            memoryHeap: NV_ENC_MEMORY_HEAP::NV_ENC_MEMORY_HEAP_SYSMEM_CACHED,
            ..Default::default()
        };
        let status = unsafe { create_bitstream(self.encoder, &mut bitstream) };
        self.check(status, "nvEncCreateBitstreamBuffer")?;
        if bitstream.bitstreamBuffer.is_null() {
            return Err(other("NVENC returned no bitstream buffer"));
        }
        self.bitstream = bitstream.bitstreamBuffer;

        self.width = width;
        self.height = height;
        self.frame_index = 0;
        Ok(())
    }

    fn release_buffers(&mut self) {
        unsafe {
            if !self.input.is_null() {
                if let Some(destroy) = self.api.nvEncDestroyInputBuffer {
                    let _ = destroy(self.encoder, self.input);
                }
                self.input = ptr::null_mut();
            }
            if !self.bitstream.is_null() {
                if let Some(destroy) = self.api.nvEncDestroyBitstreamBuffer {
                    let _ = destroy(self.encoder, self.bitstream);
                }
                self.bitstream = ptr::null_mut();
            }
        }
        self.width = 0;
        self.height = 0;
    }

    /// Encodes one I420 frame and returns the Annex-B access unit.
    pub fn encode(&mut self, frame: &Frame) -> Result<NvencUnit> {
        let FrameData::I420 { strides, planes } = &frame.data else {
            return Err(other("NVENC input must be I420"));
        };
        let (width, height) = (frame.width, frame.height);
        if width == 0 || height == 0 || width % 2 != 0 || height % 2 != 0 {
            return Err(other("NVENC requires positive, even dimensions"));
        }
        if self.width != width || self.height != height {
            // Size changes rebuild the session buffers (rare: display switch).
            self.release_buffers();
            self.initialize(width, height)?;
        }

        let lock_input = self
            .api
            .nvEncLockInputBuffer
            .ok_or_else(|| other("nvEncLockInputBuffer missing"))?;
        let mut locked = NV_ENC_LOCK_INPUT_BUFFER {
            version: NV_ENC_LOCK_INPUT_BUFFER_VER,
            inputBuffer: self.input,
            ..Default::default()
        };
        let status = unsafe { lock_input(self.encoder, &mut locked) };
        self.check(status, "nvEncLockInputBuffer")?;
        let pitch = locked.pitch as usize;
        if locked.bufferDataPtr.is_null() || pitch < width as usize {
            let _ = self.unlock_input();
            return Err(other("NVENC input buffer is unusable"));
        }
        unsafe {
            let base = locked.bufferDataPtr.cast::<u8>();
            for row in 0..height as usize {
                let src = &planes[0][row * strides[0]..row * strides[0] + width as usize];
                ptr::copy_nonoverlapping(src.as_ptr(), base.add(row * pitch), width as usize);
            }
            let uv = base.add(pitch * height as usize);
            for row in 0..(height as usize) / 2 {
                let src = &planes[1][row * strides[1]..row * strides[1] + (width as usize) / 2];
                let src2 = &planes[2][row * strides[2]..row * strides[2] + (width as usize) / 2];
                for col in 0..(width as usize) / 2 {
                    *uv.add(row * pitch + col * 2) = src[col];
                    *uv.add(row * pitch + col * 2 + 1) = src2[col];
                }
            }
        }
        self.unlock_input()?;

        let flags = if self.force_idr {
            NV_ENC_PIC_FLAGS::NV_ENC_PIC_FLAG_FORCEIDR as u32
        } else {
            0
        };
        self.force_idr = false;
        let mut pic = NV_ENC_PIC_PARAMS {
            version: NV_ENC_PIC_PARAMS_VER,
            inputWidth: width,
            inputHeight: height,
            encodePicFlags: flags,
            frameIdx: self.frame_index,
            inputTimeStamp: frame.pts_us * 10,
            inputDuration: (10_000_000 / u64::from(self.fps.max(1))).max(1),
            inputBuffer: self.input,
            outputBitstream: self.bitstream,
            bufferFmt: NV_ENC_BUFFER_FORMAT::NV_ENC_BUFFER_FORMAT_NV12,
            pictureStruct: NV_ENC_PIC_STRUCT::NV_ENC_PIC_STRUCT_FRAME,
            pictureType: NV_ENC_PIC_TYPE::NV_ENC_PIC_TYPE_UNKNOWN,
            ..Default::default()
        };
        self.frame_index = self.frame_index.wrapping_add(1);
        let encode_picture = self
            .api
            .nvEncEncodePicture
            .ok_or_else(|| other("nvEncEncodePicture missing"))?;
        let status = unsafe { encode_picture(self.encoder, &mut pic) };
        self.check(status, "nvEncEncodePicture")?;

        let lock_bitstream = self
            .api
            .nvEncLockBitstream
            .ok_or_else(|| other("nvEncLockBitstream missing"))?;
        let mut locked_bits = NV_ENC_LOCK_BITSTREAM {
            version: NV_ENC_LOCK_BITSTREAM_VER,
            outputBitstream: self.bitstream,
            ..Default::default()
        };
        let status = unsafe { lock_bitstream(self.encoder, &mut locked_bits) };
        self.check(status, "nvEncLockBitstream")?;
        let size = locked_bits.bitstreamSizeInBytes as usize;
        if locked_bits.bitstreamBufferPtr.is_null() || size == 0 {
            let _ = self.unlock_bitstream();
            return Err(other("NVENC returned an empty bitstream"));
        }
        let mut annex_b = vec![0u8; size];
        unsafe {
            ptr::copy_nonoverlapping(
                locked_bits.bitstreamBufferPtr.cast::<u8>(),
                annex_b.as_mut_ptr(),
                size,
            );
        }
        let keyframe =
            locked_bits.pictureType == NV_ENC_PIC_TYPE::NV_ENC_PIC_TYPE_IDR;
        self.unlock_bitstream()?;

        Ok(NvencUnit { annex_b, keyframe })
    }

    fn unlock_input(&self) -> Result<()> {
        let unlock = self
            .api
            .nvEncUnlockInputBuffer
            .ok_or_else(|| other("nvEncUnlockInputBuffer missing"))?;
        let status = unsafe { unlock(self.encoder, self.input) };
        self.check(status, "nvEncUnlockInputBuffer")
    }

    fn unlock_bitstream(&self) -> Result<()> {
        let unlock = self
            .api
            .nvEncUnlockBitstream
            .ok_or_else(|| other("nvEncUnlockBitstream missing"))?;
        let status = unsafe { unlock(self.encoder, self.bitstream) };
        self.check(status, "nvEncUnlockBitstream")
    }
}

impl Drop for NvencEncoder {
    fn drop(&mut self) {
        self.release_buffers();
        unsafe {
            if let Some(destroy) = self.api.nvEncDestroyEncoder {
                let _ = destroy(self.encoder);
            }
        }
    }
}

fn other(message: impl Into<String>) -> Error {
    Error::new(ErrorKind::Other, message.into())
}
