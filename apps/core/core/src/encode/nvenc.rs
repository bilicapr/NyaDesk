//! NVIDIA NVENC hardware H.264/HEVC encoder (Windows, dynamic nvEncodeAPI load).
//!
//! Supports zero-copy D3D11 NV12 GPU texture input (`NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX`)
//! when the capture surface resides on the NVIDIA GPU, and falls back seamlessly
//! to a cached system-memory NVENC input buffer for hybrid-GPU or CPU NV12/I420 frames.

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
    ID3D11Texture2D,
};
use windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory1, IDXGIAdapter, IDXGIAdapter1, IDXGIFactory1,
};
use windows::core::Interface;

use crate::encode::h264::Codec;
use crate::frame::{Frame, FrameData};

const BITSTREAM_BUFFER_BYTES: u32 = 4 << 20;

/// Owns the NVENC system-memory input buffer lock for the duration of one
/// frame copy. Every exit path (including `?` from readback or validation)
/// releases the lock in `Drop`; a successful path unlocks explicitly first so
/// the driver error is still reported to the caller.
struct InputBufferLock {
    unlock: PNVENCUNLOCKINPUTBUFFER,
    encoder: *mut c_void,
    input: *mut c_void,
    armed: bool,
}

impl InputBufferLock {
    fn new(api: &NV_ENCODE_API_FUNCTION_LIST, encoder: *mut c_void, input: *mut c_void) -> Self {
        Self {
            unlock: api.nvEncUnlockInputBuffer,
            encoder,
            input,
            armed: true,
        }
    }

    /// Disarms the guard and unlocks the buffer, returning the raw driver status.
    fn unlock(mut self) -> Result<NVENCSTATUS> {
        self.armed = false;
        let unlock = self
            .unlock
            .ok_or_else(|| other("nvEncUnlockInputBuffer missing"))?;
        Ok(unsafe { unlock(self.encoder, self.input) })
    }
}

impl Drop for InputBufferLock {
    fn drop(&mut self) {
        if self.armed {
            if let Some(unlock) = self.unlock {
                let _ = unsafe { unlock(self.encoder, self.input) };
            }
        }
    }
}

struct RegisteredSurface {
    raw_key: usize,
    subresource: u32,
    handle: *mut c_void,
    /// Keeps the D3D11 texture alive so its pointer address cannot be recycled
    /// while registered with NVENC.
    _texture: ID3D11Texture2D,
}

pub struct NvencEncoder {
    _library: libloading::Library,
    api: NV_ENCODE_API_FUNCTION_LIST,
    device: ID3D11Device,
    /// Raw pointer identity of the D3D11 device used to open the active NVENC session.
    device_key: usize,
    /// True once we know a capture D3D11 device cannot host NVENC (e.g. hybrid iGPU display).
    external_device_rejected: bool,
    encoder: *mut c_void,
    initialized: bool,
    input: *mut c_void,
    bitstream: *mut c_void,
    registered: Vec<RegisteredSurface>,
    readback_y: Vec<u8>,
    readback_uv: Vec<u8>,
    width: u32,
    height: u32,
    fps: u32,
    bitrate_bps: u32,
    codec: Codec,
    frame_index: u32,
    force_idr: bool,
    needs_reinit: bool,
}

unsafe impl Send for NvencEncoder {}

#[derive(Debug)]
pub struct NvencUnit {
    pub annex_b: Vec<u8>,
    pub keyframe: bool,
    /// True when the packet itself carries SPS/PPS/VPS, decided by the single
    /// start-code walk in [`NvencEncoder::encode`] rather than a second one.
    pub has_config: bool,
}

/// Loads the NVENC runtime from trusted locations only (W-N9).
///
/// `libloading::Library::new` maps to `LoadLibraryW` with the legacy search
/// order, which includes the current working directory; a writable install
/// directory next to the executable could plant a rogue `nvEncodeAPI64.dll`
/// that the host executes. `LOAD_LIBRARY_SEARCH_APPLICATION_DIR |
/// LOAD_LIBRARY_SEARCH_SYSTEM32` restricts the search to the application
/// directory and System32, never the CWD or PATH.
fn load_nvenc_library() -> Result<libloading::Library> {
    use libloading::os::windows::{
        LOAD_LIBRARY_SEARCH_APPLICATION_DIR, LOAD_LIBRARY_SEARCH_SYSTEM32,
    };

    let flags = LOAD_LIBRARY_SEARCH_APPLICATION_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32;
    let mut last_error = None;
    for name in ["nvEncodeAPI64.dll", "nvEncodeAPI.dll"] {
        match unsafe { libloading::os::windows::Library::load_with_flags(name, flags) } {
            Ok(library) => return Ok(library.into()),
            Err(error) => last_error = Some(error),
        }
    }
    let detail = last_error
        .map(|error| error.to_string())
        .unwrap_or_else(|| "driver runtime not found".to_owned());
    Err(other(format!("load nvEncodeAPI: {detail}")))
}

impl NvencEncoder {
    pub fn new(bitrate_bps: u32, fps: u32, codec: Codec) -> Result<Self> {
        let library = load_nvenc_library()?;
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
            return Err(other(format!(
                "NvEncodeAPICreateInstance failed: {status:?}"
            )));
        }

        let (device, encoder) = open_nvidia_session(&api)?;
        let device_key = device.as_raw() as usize;

        Ok(Self {
            _library: library,
            api,
            device,
            device_key,
            external_device_rejected: false,
            encoder,
            initialized: false,
            input: ptr::null_mut(),
            bitstream: ptr::null_mut(),
            registered: Vec::new(),
            readback_y: Vec::new(),
            readback_uv: Vec::new(),
            width: 0,
            height: 0,
            fps,
            bitrate_bps,
            codec,
            frame_index: 0,
            force_idr: false,
            needs_reinit: false,
        })
    }

    pub fn force_intra_frame(&mut self) {
        self.force_idr = true;
    }

    /// Bitrate programmed into the NVENC session. `reconfigure` applies live
    /// through `nvEncReconfigureEncoder`, so this tracks the latest target.
    pub fn applied_bitrate_bps(&self) -> u32 {
        self.bitrate_bps
    }

    pub fn reconfigure(&mut self, bitrate_bps: u32, fps: u32) {
        if self.bitrate_bps == bitrate_bps && self.fps == fps {
            return;
        }
        let fps_changed = self.fps != fps;
        self.bitrate_bps = bitrate_bps;
        self.fps = fps;
        if self.initialized && self.width > 0 && self.height > 0 {
            if self.try_reconfigure_live(fps_changed).is_err() {
                self.needs_reinit = true;
                self.force_idr = true;
            }
        }
    }

    fn build_config(&self, width: u32, height: u32) -> (NV_ENC_CONFIG, NV_ENC_INITIALIZE_PARAMS) {
        let (encode_guid, profile_guid) = match self.codec {
            Codec::H264 => (NV_ENC_CODEC_H264_GUID, NV_ENC_H264_PROFILE_HIGH_GUID),
            Codec::Hevc => (NV_ENC_CODEC_HEVC_GUID, NV_ENC_HEVC_PROFILE_MAIN_GUID),
        };
        // Query official P1 + ULTRA_LOW_LATENCY preset defaults instead of
        // starting from an all-zero NV_ENC_CONFIG struct.
        let mut config = self
            .load_preset_config(encode_guid)
            .unwrap_or_else(|| NV_ENC_CONFIG {
                version: NV_ENC_CONFIG_VER,
                ..Default::default()
            });
        config.version = NV_ENC_CONFIG_VER;
        config.profileGUID = profile_guid;
        // Long GOP on reliable QUIC transport: avoid periodic 2s IDR bursts;
        // recovery IDRs are issued immediately via force_intra_frame().
        config.gopLength = self.fps.saturating_mul(60).max(300);
        config.frameIntervalP = 1; // no B-frames, ultra-low latency
        config.rcParams.version = NV_ENC_RC_PARAMS_VER;
        config.rcParams.rateControlMode = NV_ENC_PARAMS_RC_MODE::NV_ENC_PARAMS_RC_CBR;
        config.rcParams.averageBitRate = self.bitrate_bps;
        config.rcParams.maxBitRate = self
            .bitrate_bps
            .saturating_add(self.bitrate_bps / 8);
        // Tight low-latency VBV keeps frame sizes smooth over WAN P2P.
        let frame_bits = (self.bitrate_bps / self.fps.max(1)).max(self.bitrate_bps / 60);
        config.rcParams.vbvBufferSize = frame_bits.saturating_mul(3).max(131_072);
        config.rcParams.vbvInitialDelay = config.rcParams.vbvBufferSize;
        config.rcParams.lowDelayKeyFrameScale = 1;
        config.rcParams.set_zeroReorderDelay(1);
        unsafe {
            match self.codec {
                Codec::H264 => {
                    config.encodeCodecConfig.h264Config.chromaFormatIDC = 1;
                    config.encodeCodecConfig.h264Config.set_repeatSPSPPS(1);
                    config.encodeCodecConfig.h264Config.set_disableSPSPPS(0);
                    config.encodeCodecConfig.h264Config.idrPeriod = config.gopLength;
                }
                Codec::Hevc => {
                    config.encodeCodecConfig.hevcConfig.set_chromaFormatIDC(1);
                    config.encodeCodecConfig.hevcConfig.set_repeatSPSPPS(1);
                    config.encodeCodecConfig.hevcConfig.set_disableSPSPPS(0);
                    config.encodeCodecConfig.hevcConfig.idrPeriod = config.gopLength;
                }
            }
        }

        let params = NV_ENC_INITIALIZE_PARAMS {
            version: NV_ENC_INITIALIZE_PARAMS_VER,
            encodeGUID: encode_guid,
            presetGUID: NV_ENC_PRESET_P1_GUID,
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
            ..Default::default()
        };
        (config, params)
    }

    fn load_preset_config(&self, encode_guid: GUID) -> Option<NV_ENC_CONFIG> {
        let get_preset = self.api.nvEncGetEncodePresetConfigEx?;
        let mut preset_cfg = NV_ENC_PRESET_CONFIG {
            version: NV_ENC_PRESET_CONFIG_VER,
            presetCfg: NV_ENC_CONFIG {
                version: NV_ENC_CONFIG_VER,
                ..Default::default()
            },
            ..Default::default()
        };
        let status = unsafe {
            get_preset(
                self.encoder,
                encode_guid,
                NV_ENC_PRESET_P1_GUID,
                NV_ENC_TUNING_INFO::NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY,
                &mut preset_cfg,
            )
        };
        if status == NVENCSTATUS::NV_ENC_SUCCESS {
            Some(preset_cfg.presetCfg)
        } else {
            None
        }
    }

    fn try_reconfigure_live(&mut self, force_idr: bool) -> Result<()> {
        let Some(reconfigure) = self.api.nvEncReconfigureEncoder else {
            return Err(other("nvEncReconfigureEncoder missing"));
        };
        let (mut config, mut params) = self.build_config(self.width, self.height);
        params.encodeConfig = &mut config;
        let mut reinit = NV_ENC_RECONFIGURE_PARAMS {
            version: NV_ENC_RECONFIGURE_PARAMS_VER,
            reInitEncodeParams: params,
            ..Default::default()
        };
        // Avoid forcing a huge IDR burst during ABR bitrate step-down; only
        // force IDR when FPS / timing changes require a fresh GOP.
        reinit.set_forceIDR(u32::from(force_idr));
        let status = unsafe { reconfigure(self.encoder, &mut reinit) };
        self.check(status, "nvEncReconfigureEncoder")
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

    /// Destroys and recreates the NVENC encode session cleanly before calling
    /// `nvEncInitializeEncoder` again (NVENC forbids calling `nvEncInitializeEncoder`
    /// twice on the same session and returns `NV_ENC_ERR_ENCODER_ALREADY_INITIALIZED`).
    fn reopen_session(&mut self, target_device: Option<ID3D11Device>) -> Result<()> {
        self.release_buffers();
        unsafe {
            if !self.encoder.is_null() {
                if let Some(destroy) = self.api.nvEncDestroyEncoder {
                    let _ = destroy(self.encoder);
                }
                self.encoder = ptr::null_mut();
            }
        }
        self.initialized = false;

        if let Some(dev) = target_device {
            match open_session_on_device(&self.api, &dev) {
                Ok(enc) => {
                    self.device_key = dev.as_raw() as usize;
                    self.device = dev;
                    self.encoder = enc;
                    return Ok(());
                }
                Err(_) => {
                    self.external_device_rejected = true;
                }
            }
        }
        let enc = match open_session_on_device(&self.api, &self.device) {
            Ok(enc) => enc,
            Err(_) => {
                let (dev, enc) = open_nvidia_session(&self.api)?;
                self.device_key = dev.as_raw() as usize;
                self.device = dev;
                enc
            }
        };
        self.encoder = enc;
        Ok(())
    }

    fn initialize(&mut self, width: u32, height: u32, allocate_sysmem_input: bool) -> Result<()> {
        if self.initialized {
            self.reopen_session(None)?;
        }
        let (mut config, mut params) = self.build_config(width, height);
        params.encodeConfig = &mut config;
        let init = self
            .api
            .nvEncInitializeEncoder
            .ok_or_else(|| other("nvEncInitializeEncoder missing"))?;
        let status = unsafe { init(self.encoder, &mut params) };
        self.check(status, "nvEncInitializeEncoder")?;
        self.initialized = true;

        if allocate_sysmem_input {
            self.ensure_sysmem_input(width, height)?;
        }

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
        self.needs_reinit = false;
        self.force_idr = true;
        Ok(())
    }

    fn ensure_sysmem_input(&mut self, width: u32, height: u32) -> Result<()> {
        if !self.input.is_null() {
            return Ok(());
        }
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
        Ok(())
    }

    fn register_or_get_d3d11(
        &mut self,
        texture: &ID3D11Texture2D,
        subresource: u32,
        width: u32,
        height: u32,
    ) -> Result<*mut c_void> {
        let raw_key = texture.as_raw() as usize;
        if let Some(entry) = self
            .registered
            .iter()
            .find(|r| r.raw_key == raw_key && r.subresource == subresource)
        {
            return Ok(entry.handle);
        }
        // Keep the cache bounded to capture ring slots.
        if self.registered.len() >= 6 {
            self.unregister_all();
        }
        let register = self
            .api
            .nvEncRegisterResource
            .ok_or_else(|| other("nvEncRegisterResource missing"))?;
        let mut reg = NV_ENC_REGISTER_RESOURCE {
            version: NV_ENC_REGISTER_RESOURCE_VER,
            resourceType: NV_ENC_INPUT_RESOURCE_TYPE::NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX,
            width,
            height,
            pitch: 0,
            subResourceIndex: subresource,
            resourceToRegister: texture.as_raw().cast::<c_void>(),
            registeredResource: ptr::null_mut(),
            bufferFormat: NV_ENC_BUFFER_FORMAT::NV_ENC_BUFFER_FORMAT_NV12,
            ..Default::default()
        };
        let status = unsafe { register(self.encoder, &mut reg) };
        self.check(status, "nvEncRegisterResource")?;
        if reg.registeredResource.is_null() {
            return Err(other("nvEncRegisterResource returned null handle"));
        }
        self.registered.push(RegisteredSurface {
            raw_key,
            subresource,
            handle: reg.registeredResource,
            _texture: texture.clone(),
        });
        Ok(reg.registeredResource)
    }

    fn unregister_all(&mut self) {
        if let Some(unregister) = self.api.nvEncUnregisterResource {
            for entry in self.registered.drain(..) {
                if !entry.handle.is_null() && !self.encoder.is_null() {
                    let _ = unsafe { unregister(self.encoder, entry.handle) };
                }
            }
        } else {
            self.registered.clear();
        }
    }

    fn release_buffers(&mut self) {
        self.unregister_all();
        unsafe {
            if !self.input.is_null() && !self.encoder.is_null() {
                if let Some(destroy) = self.api.nvEncDestroyInputBuffer {
                    let _ = destroy(self.encoder, self.input);
                }
                self.input = ptr::null_mut();
            }
            if !self.bitstream.is_null() && !self.encoder.is_null() {
                if let Some(destroy) = self.api.nvEncDestroyBitstreamBuffer {
                    let _ = destroy(self.encoder, self.bitstream);
                }
                self.bitstream = ptr::null_mut();
            }
        }
        self.width = 0;
        self.height = 0;
    }

    /// Encodes one zero-copy D3D11 NV12, CPU NV12, or I420 frame and returns
    /// the Annex-B access unit.
    pub fn encode(&mut self, frame: &Frame) -> Result<NvencUnit> {
        let (width, height) = (frame.width, frame.height);
        if width == 0 || height == 0 || width % 2 != 0 || height % 2 != 0 {
            return Err(other("NVENC requires positive, even dimensions"));
        }

        // If a D3D11 GPU surface arrives on a different D3D11 device than our
        // current NVENC session, attempt once to bind NVENC directly to the
        // capture device for zero-copy GPU encoding.
        let mut use_d3d11_direct = false;
        if let FrameData::D3d11Nv12 { surface } = &frame.data {
            let cap_dev_key = surface.device.as_raw() as usize;
            if cap_dev_key == self.device_key {
                use_d3d11_direct = true;
            } else if !self.external_device_rejected {
                self.reopen_session(Some(surface.device.clone()))?;
                use_d3d11_direct = self.device_key == cap_dev_key;
            }
        }

        if self.width != width || self.height != height || self.needs_reinit || !self.initialized {
            self.initialize(width, height, !use_d3d11_direct)?;
        }

        if use_d3d11_direct {
            if let FrameData::D3d11Nv12 { surface } = &frame.data {
                let reg_handle = self.register_or_get_d3d11(
                    &surface.texture,
                    surface.subresource,
                    width,
                    height,
                )?;
                let map_input = self
                    .api
                    .nvEncMapInputResource
                    .ok_or_else(|| other("nvEncMapInputResource missing"))?;
                let mut mapped = NV_ENC_MAP_INPUT_RESOURCE {
                    version: NV_ENC_MAP_INPUT_RESOURCE_VER,
                    registeredResource: reg_handle,
                    ..Default::default()
                };
                let status = unsafe { map_input(self.encoder, &mut mapped) };
                self.check(status, "nvEncMapInputResource")?;
                let enc_res = self.encode_input_handle(
                    mapped.mappedResource,
                    width,
                    height,
                    frame.pts_us,
                );
                if let Some(unmap) = self.api.nvEncUnmapInputResource {
                    let _ = unsafe { unmap(self.encoder, mapped.mappedResource) };
                }
                return enc_res;
            }
        }

        // CPU NV12 / I420 / hybrid-GPU readback path
        self.ensure_sysmem_input(width, height)?;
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
        // F-17: from here on every exit path must unlock the NVENC input buffer.
        // The guard unlocks in Drop on early returns (e.g. readback_nv12 errors,
        // a panic while slicing I420 planes) and is disarmed by the explicit
        // unlock below, which still propagates the driver status.
        let input_lock = InputBufferLock::new(&self.api, self.encoder, self.input);
        let pitch = locked.pitch as usize;
        if locked.bufferDataPtr.is_null() || pitch < width as usize {
            return Err(other("NVENC input buffer is unusable"));
        }
        let copy_res = match &frame.data {
            FrameData::Nv12 {
                y_stride,
                uv_stride,
                y,
                uv,
            } => {
                copy_nv12_to_locked(
                    locked.bufferDataPtr.cast::<u8>(),
                    pitch,
                    width as usize,
                    height as usize,
                    *y_stride,
                    *uv_stride,
                    y,
                    uv,
                );
                Ok(())
            }
            FrameData::D3d11Nv12 { surface } => {
                surface.readback_nv12(width, height, &mut self.readback_y, &mut self.readback_uv)?;
                copy_nv12_to_locked(
                    locked.bufferDataPtr.cast::<u8>(),
                    pitch,
                    width as usize,
                    height as usize,
                    width as usize,
                    width as usize,
                    &self.readback_y,
                    &self.readback_uv,
                );
                Ok(())
            }
            FrameData::I420 { strides, planes } => {
                unsafe {
                    let base = locked.bufferDataPtr.cast::<u8>();
                    for row in 0..height as usize {
                        let src =
                            &planes[0][row * strides[0]..row * strides[0] + width as usize];
                        ptr::copy_nonoverlapping(
                            src.as_ptr(),
                            base.add(row * pitch),
                            width as usize,
                        );
                    }
                    let uv = base.add(pitch * height as usize);
                    for row in 0..(height as usize) / 2 {
                        let src =
                            &planes[1][row * strides[1]..row * strides[1] + (width as usize) / 2];
                        let src2 =
                            &planes[2][row * strides[2]..row * strides[2] + (width as usize) / 2];
                        for col in 0..(width as usize) / 2 {
                            *uv.add(row * pitch + col * 2) = src[col];
                            *uv.add(row * pitch + col * 2 + 1) = src2[col];
                        }
                    }
                }
                Ok(())
            }
            _ => Err(other("NVENC input must be D3D11 NV12, NV12, or I420")),
        };
        let unlock_status = input_lock.unlock()?;
        self.check(unlock_status, "nvEncUnlockInputBuffer")?;
        copy_res?;

        self.encode_input_handle(self.input, width, height, frame.pts_us)
    }

    fn encode_input_handle(
        &mut self,
        input_handle: *mut c_void,
        width: u32,
        height: u32,
        pts_us: u64,
    ) -> Result<NvencUnit> {
        let flags = if self.force_idr {
            (NV_ENC_PIC_FLAGS::NV_ENC_PIC_FLAG_FORCEIDR as u32)
                | (NV_ENC_PIC_FLAGS::NV_ENC_PIC_FLAG_OUTPUT_SPSPPS as u32)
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
            inputTimeStamp: pts_us * 10,
            inputDuration: (10_000_000 / u64::from(self.fps.max(1))).max(1),
            inputBuffer: input_handle,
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
        let mut annex_b = Vec::with_capacity(size);
        unsafe {
            ptr::copy_nonoverlapping(
                locked_bits.bitstreamBufferPtr.cast::<u8>(),
                annex_b.as_mut_ptr(),
                size,
            );
            annex_b.set_len(size);
        }
        let keyframe = locked_bits.pictureType == NV_ENC_PIC_TYPE::NV_ENC_PIC_TYPE_IDR;
        self.unlock_bitstream()?;

        let has_config = super::nal::scan(self.codec, &annex_b).has_config;
        Ok(NvencUnit {
            annex_b,
            keyframe,
            has_config,
        })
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

#[allow(clippy::too_many_arguments)]
fn copy_nv12_to_locked(
    base: *mut u8,
    pitch: usize,
    w: usize,
    h: usize,
    y_stride: usize,
    uv_stride: usize,
    y: &[u8],
    uv: &[u8],
) {
    unsafe {
        if y_stride == pitch && pitch == w {
            ptr::copy_nonoverlapping(y.as_ptr(), base, w * h);
        } else {
            for row in 0..h {
                ptr::copy_nonoverlapping(y.as_ptr().add(row * y_stride), base.add(row * pitch), w);
            }
        }
        let uv_dst = base.add(pitch * h);
        if uv_stride == pitch && pitch == w {
            ptr::copy_nonoverlapping(uv.as_ptr(), uv_dst, w * (h / 2));
        } else {
            for row in 0..(h / 2) {
                ptr::copy_nonoverlapping(
                    uv.as_ptr().add(row * uv_stride),
                    uv_dst.add(row * pitch),
                    w,
                );
            }
        }
    }
}

fn open_session_on_device(
    api: &NV_ENCODE_API_FUNCTION_LIST,
    device: &ID3D11Device,
) -> Result<*mut c_void> {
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
        Ok(encoder)
    } else {
        Err(other(format!("open NVENC session failed: {status:?}")))
    }
}

fn open_nvidia_session(
    api: &NV_ENCODE_API_FUNCTION_LIST,
) -> Result<(ID3D11Device, *mut c_void)> {
    let feature_levels = [
        D3D_FEATURE_LEVEL_11_1,
        D3D_FEATURE_LEVEL_11_0,
        D3D_FEATURE_LEVEL_10_1,
    ];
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
        match open_session_on_device(api, &device) {
            Ok(encoder) => return Ok((device, encoder)),
            Err(err) => {
                last_error = format!("vendor {vendor:#x}: {err}");
            }
        }
    }
    Err(other(last_error))
}

impl Drop for NvencEncoder {
    fn drop(&mut self) {
        self.release_buffers();
        unsafe {
            if !self.encoder.is_null() {
                if let Some(destroy) = self.api.nvEncDestroyEncoder {
                    let _ = destroy(self.encoder);
                }
            }
        }
    }
}

fn other(message: impl Into<String>) -> Error {
    Error::new(ErrorKind::Other, message.into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    static UNLOCK_CALLS: AtomicUsize = AtomicUsize::new(0);

    unsafe extern "C" fn fake_unlock(_encoder: *mut c_void, _input: *mut c_void) -> NVENCSTATUS {
        UNLOCK_CALLS.fetch_add(1, Ordering::SeqCst);
        NVENCSTATUS::NV_ENC_SUCCESS
    }

    fn guard() -> InputBufferLock {
        InputBufferLock {
            unlock: Some(fake_unlock),
            encoder: ptr::null_mut(),
            input: ptr::null_mut(),
            armed: true,
        }
    }

    #[test]
    fn input_lock_guard_unlocks_on_drop() {
        UNLOCK_CALLS.store(0, Ordering::SeqCst);
        {
            let _guard = guard();
        }
        assert_eq!(UNLOCK_CALLS.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn input_lock_guard_explicit_unlock_runs_once() {
        UNLOCK_CALLS.store(0, Ordering::SeqCst);
        let status = guard().unlock().expect("unlock function");
        assert_eq!(status, NVENCSTATUS::NV_ENC_SUCCESS);
        assert_eq!(UNLOCK_CALLS.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn input_lock_guard_without_function_is_inert() {
        UNLOCK_CALLS.store(0, Ordering::SeqCst);
        let mut guard = guard();
        guard.unlock = None;
        assert!(guard.unlock().is_err());
        assert_eq!(UNLOCK_CALLS.load(Ordering::SeqCst), 0);
    }
}
