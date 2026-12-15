//! Stable C interface. All buffers returned by the decoder are owned by Rust
//! and recycled through the internal frame buffer pool on release.

use std::cell::RefCell;
use std::collections::HashMap;
use std::ffi::{CString, c_char, c_int, c_void};
use std::ptr;
use std::sync::{LazyLock, Mutex};

#[cfg(windows)]
use crate::decode::ffmpeg::FfmpegDecoder;
use crate::decode::h264::{
    CodecHint, DecodeError, DecodedFrame, DecodedYuvFrame, H264Decoder, release_frame_buffer,
};

enum DecoderImpl {
    #[cfg(windows)]
    Ffmpeg(FfmpegDecoder),
    Software(H264Decoder),
}

thread_local! {
    static LAST_ERROR: RefCell<Option<CString>> = const { RefCell::new(None) };
}

fn clear_error() {
    LAST_ERROR.with(|error| *error.borrow_mut() = None);
}

fn set_error(message: impl ToString) {
    let message = message.to_string().replace('\0', "\\0");
    LAST_ERROR.with(|error| *error.borrow_mut() = CString::new(message).ok());
}

/// D14: exact byte length of every decoded pixel buffer currently owned by C,
/// keyed by the data pointer. The free entry points take the length from this
/// registry, never from caller-supplied `len`, `stride` or `height`, so a
/// wrong or tampered value can no longer rebuild a mis-sized `Vec<u8>` or
/// read/write outside the allocation.
static LIVE_DECODE_BUFFERS: LazyLock<Mutex<HashMap<usize, usize>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Hands a decoded pixel buffer to C and records its real length. Empty
/// buffers are returned as (null, 0) and are not registered.
fn hand_out_decoded_buffer(buf: Vec<u8>) -> (*mut u8, usize) {
    let len = buf.len();
    if len == 0 {
        return (ptr::null_mut(), 0);
    }
    let data = Box::into_raw(buf.into_boxed_slice()).cast::<u8>();
    LIVE_DECODE_BUFFERS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .insert(data as usize, len);
    (data, len)
}

/// Reclaims a buffer previously returned by [`hand_out_decoded_buffer`] using
/// its registered length. Unknown pointers (never returned by this library,
/// or already freed) are ignored instead of being turned into a `Vec`.
fn reclaim_decoded_buffer(data: *mut u8) {
    if data.is_null() {
        return;
    }
    let registered = LIVE_DECODE_BUFFERS
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
        .remove(&(data as usize));
    if let Some(len) = registered {
        let slice = ptr::slice_from_raw_parts_mut(data, len);
        let vec = Vec::from(unsafe { Box::from_raw(slice) });
        release_frame_buffer(vec);
    }
}

/// Returns a NUL-terminated static version string. Never freed by the caller.
#[unsafe(no_mangle)]
pub extern "C" fn nyadesk_core_version() -> *const c_char {
    static VERSION_C: &[u8] = concat!(env!("CARGO_PKG_VERSION"), "\0").as_bytes();
    VERSION_C.as_ptr().cast()
}

/// Returns the calling thread's latest error as UTF-8, or NULL. It is owned
/// by Rust and valid until the next create/decode call on this thread or thread exit.
#[unsafe(no_mangle)]
pub extern "C" fn nyadesk_core_last_error() -> *const c_char {
    LAST_ERROR.with(|error| error.borrow().as_ref().map_or(ptr::null(), |s| s.as_ptr()))
}

pub struct NyadeskDecoder {
    inner: DecoderImpl,
    hardware: bool,
}

impl NyadeskDecoder {
    fn flush(&mut self) {
        match &mut self.inner {
            #[cfg(windows)]
            DecoderImpl::Ffmpeg(decoder) => decoder.flush(),
            DecoderImpl::Software(decoder) => decoder.flush(),
        }
    }

    fn decode(
        &mut self,
        annex_b: &[u8],
        _width: u32,
        _height: u32,
    ) -> Result<Option<DecodedFrame>, DecodeError> {
        let first = match &mut self.inner {
            #[cfg(windows)]
            DecoderImpl::Ffmpeg(decoder) => {
                let res = decoder.decode(annex_b);
                if res.is_ok() {
                    self.hardware = decoder.is_hardware();
                }
                res
            }
            DecoderImpl::Software(decoder) => {
                return decoder
                    .decode(annex_b)
                    .map_err(|e| DecodeError::Recoverable(e.to_string()));
            }
        };
        #[cfg(windows)]
        {
            match first {
                Ok(frame) => Ok(frame),
                // Only fall back to OpenH264 if FFmpeg failed to initialize for H.264.
                // Never permanently destroy FFmpeg on mid-stream packet corruption!
                Err(DecodeError::InitFailed(init_err)) => {
                    let is_h264 = match &self.inner {
                        DecoderImpl::Ffmpeg(d) => {
                            matches!(d.codec_hint(), CodecHint::Auto | CodecHint::H264)
                        }
                        DecoderImpl::Software(_) => true,
                    };
                    if !is_h264 {
                        return Err(DecodeError::InitFailed(init_err));
                    }
                    let decoder = H264Decoder::new()
                        .map_err(|error| DecodeError::InitFailed(error.to_string()))?;
                    self.inner = DecoderImpl::Software(decoder);
                    self.hardware = false;
                    match &mut self.inner {
                        DecoderImpl::Software(decoder) => decoder
                            .decode(annex_b)
                            .map_err(|e| DecodeError::Recoverable(e.to_string())),
                        #[allow(unreachable_patterns)]
                        _ => Ok(None),
                    }
                }
                Err(other) => Err(other),
            }
        }
        #[cfg(not(windows))]
        {
            let _ = first;
            Ok(None)
        }
    }

    fn decode_yuv_ex(
        &mut self,
        annex_b: &[u8],
        codec_hint: CodecHint,
        color_flags: u32,
        prefer_d3d11: bool,
    ) -> Result<Option<DecodedYuvFrame>, DecodeError> {
        // H.264 can fall back to OpenH264. A later HEVC switch still needs FFmpeg.
        #[cfg(windows)]
        if matches!(&self.inner, DecoderImpl::Software(_))
            && codec_hint == CodecHint::Hevc
            && FfmpegDecoder::supports_hevc()
        {
            let decoder = FfmpegDecoder::new().map_err(DecodeError::InitFailed)?;
            self.inner = DecoderImpl::Ffmpeg(decoder);
        }
        let first = match &mut self.inner {
            #[cfg(windows)]
            DecoderImpl::Ffmpeg(decoder) => {
                let res = decoder.decode_yuv_ex(annex_b, codec_hint, color_flags, prefer_d3d11);
                if res.is_ok() {
                    self.hardware = decoder.is_hardware();
                }
                res
            }
            DecoderImpl::Software(decoder) => {
                if matches!(codec_hint, CodecHint::Hevc | CodecHint::Av1) {
                    return Err(DecodeError::InitFailed(
                        "OpenH264 software decoder supports H.264 only".into(),
                    ));
                }
                return decoder
                    .decode_yuv(annex_b)
                    .map_err(|e| DecodeError::Recoverable(e.to_string()));
            }
        };
        #[cfg(windows)]
        {
            match first {
                Ok(frame) => Ok(frame),
                // Only fall back to OpenH264 when FFmpeg initialization itself fails
                // AND the requested stream is H.264. Mid-stream packet errors keep FFmpeg alive.
                Err(DecodeError::InitFailed(init_err)) => {
                    let allow_openh264 = matches!(codec_hint, CodecHint::Auto | CodecHint::H264);
                    if !allow_openh264 {
                        return Err(DecodeError::InitFailed(init_err));
                    }
                    let decoder = H264Decoder::new()
                        .map_err(|error| DecodeError::InitFailed(error.to_string()))?;
                    self.inner = DecoderImpl::Software(decoder);
                    self.hardware = false;
                    match &mut self.inner {
                        DecoderImpl::Software(decoder) => decoder
                            .decode_yuv(annex_b)
                            .map_err(|e| DecodeError::Recoverable(e.to_string())),
                        #[allow(unreachable_patterns)]
                        _ => Ok(None),
                    }
                }
                Err(other) => Err(other),
            }
        }
        #[cfg(not(windows))]
        {
            let _ = first;
            Ok(None)
        }
    }

    fn codec_id(&self) -> c_int {
        match &self.inner {
            #[cfg(windows)]
            DecoderImpl::Ffmpeg(decoder) => match decoder.codec_hint() {
                CodecHint::Hevc => 2,
                CodecHint::Av1 => 3,
                CodecHint::H264 | CodecHint::Auto => 1,
            },
            DecoderImpl::Software(_) => 1,
        }
    }

    fn hw_backend_cstr(&self) -> &'static [u8] {
        match &self.inner {
            #[cfg(windows)]
            DecoderImpl::Ffmpeg(decoder) => match decoder.hw_backend_name() {
                "D3D11VA" => b"D3D11VA\0",
                "D3D12VA" => b"D3D12VA\0",
                "DXVA2" => b"DXVA2\0",
                "CUDA" => b"CUDA\0",
                _ => b"FFmpeg-SW\0",
            },
            DecoderImpl::Software(_) => b"OpenH264\0",
        }
    }
}

#[repr(C)]
pub struct NyadeskYuvFrame {
    pub data: *mut u8,
    pub len: usize,
    pub width: u32,
    pub height: u32,
    pub y_stride: u32,
    pub uv_stride: u32,
    pub format: u32,
    pub uv_offset: u32,
    pub v_offset: u32,
}

impl Default for NyadeskYuvFrame {
    fn default() -> Self {
        Self {
            data: ptr::null_mut(),
            len: 0,
            width: 0,
            height: 0,
            y_stride: 0,
            uv_stride: 0,
            format: 0,
            uv_offset: 0,
            v_offset: 0,
        }
    }
}

/// Extended decoded YUV / GPU zero-copy frame returned by `nyadesk_decoder_decode_yuv_ex`.
#[repr(C)]
pub struct NyadeskYuvFrameEx {
    pub data: *mut u8,
    pub len: usize,
    pub width: u32,
    pub height: u32,
    pub y_stride: u32,
    pub uv_stride: u32,
    pub format: u32,       // 1=NV12, 2=I420, 3=P010, 4=YUV444, 5=D3D11_RGBA
    pub uv_offset: u32,
    pub v_offset: u32,
    pub color_matrix: u32, // 0=BT.601, 1=BT.709
    pub color_range: u32,  // 0=Limited, 1=Full
    pub d3d11_device: *mut c_void,
    pub d3d11_texture: *mut c_void,
    pub d3d11_slice: u32,
    pub gpu_frame: *mut c_void, // Free via nyadesk_gpu_frame_release(gpu_frame)
}

impl Default for NyadeskYuvFrameEx {
    fn default() -> Self {
        Self {
            data: ptr::null_mut(),
            len: 0,
            width: 0,
            height: 0,
            y_stride: 0,
            uv_stride: 0,
            format: 0,
            uv_offset: 0,
            v_offset: 0,
            color_matrix: 0,
            color_range: 0,
            d3d11_device: ptr::null_mut(),
            d3d11_texture: ptr::null_mut(),
            d3d11_slice: 0,
            gpu_frame: ptr::null_mut(),
        }
    }
}

#[repr(C)]
pub struct NyadeskDecodedFrame {
    pub data: *mut u8,
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub pts_us: i64,
}

impl Default for NyadeskDecodedFrame {
    fn default() -> Self {
        Self {
            data: ptr::null_mut(),
            width: 0,
            height: 0,
            stride: 0,
            pts_us: 0,
        }
    }
}

/// Creates a decoder. On failure returns NULL and sets the thread-local error.
#[unsafe(no_mangle)]
pub extern "C" fn nyadesk_decoder_create() -> *mut NyadeskDecoder {
    clear_error();
    #[cfg(windows)]
    {
        if let Ok(decoder) = FfmpegDecoder::new() {
            // `hardware` starts false until a real GPU backend is opened and confirmed.
            return Box::into_raw(Box::new(NyadeskDecoder {
                inner: DecoderImpl::Ffmpeg(decoder),
                hardware: false,
            }));
        }
    }
    match H264Decoder::new() {
        Ok(decoder) => Box::into_raw(Box::new(NyadeskDecoder {
            inner: DecoderImpl::Software(decoder),
            hardware: false,
        })),
        Err(error) => {
            set_error(error);
            ptr::null_mut()
        }
    }
}

/// Returns 1 when the decoder can open HEVC, or 0 for an H.264-only build.
#[unsafe(no_mangle)]
pub extern "C" fn nyadesk_decoder_supports_hevc() -> c_int {
    #[cfg(windows)]
    return c_int::from(FfmpegDecoder::supports_hevc());
    #[cfg(not(windows))]
    0
}

/// Flushes buffered decoder state (call on stream reset, IDR recovery, or view clear).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nyadesk_decoder_flush(dec: *mut NyadeskDecoder) {
    if !dec.is_null() {
        unsafe { (&mut *dec).flush() };
    }
}

/// Returns 1 when the decoder currently runs on the GPU, 0 for software.
#[unsafe(no_mangle)]
pub extern "C" fn nyadesk_decoder_is_hardware(dec: *const NyadeskDecoder) -> c_int {
    if dec.is_null() {
        return 0;
    }
    let decoder = unsafe { &*dec };
    c_int::from(decoder.hardware)
}

/// Returns 1 for H.264, 2 for HEVC/H.265, 3 for AV1, 0 if null.
#[unsafe(no_mangle)]
pub extern "C" fn nyadesk_decoder_codec(dec: *const NyadeskDecoder) -> c_int {
    if dec.is_null() {
        return 0;
    }
    let decoder = unsafe { &*dec };
    decoder.codec_id()
}

/// Returns a static NUL-terminated backend label ("D3D11VA", "D3D12VA", "DXVA2",
/// "CUDA", "FFmpeg-SW", "OpenH264"). Never free.
#[unsafe(no_mangle)]
pub extern "C" fn nyadesk_decoder_hw_backend(dec: *const NyadeskDecoder) -> *const c_char {
    if dec.is_null() {
        return b"Unknown\0".as_ptr().cast();
    }
    let decoder = unsafe { &*dec };
    decoder.hw_backend_cstr().as_ptr().cast()
}

/// Releases an opaque GPU frame lease returned in `NyadeskYuvFrameEx.gpu_frame`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nyadesk_gpu_frame_release(gpu_frame: *mut c_void) {
    #[cfg(windows)]
    {
        unsafe { crate::decode::ffmpeg::release_gpu_frame_owner(gpu_frame) };
    }
    #[cfg(not(windows))]
    {
        let _ = gpu_frame;
    }
}

/// Extended zero-CPU-CSC / optional GPU zero-copy decode.
///
/// Arguments:
/// - `codec_hint`: 0=auto/legacy, 1=H.264, 2=HEVC, 3=AV1 (from 30B header flags bits 3..4)
/// - `color_flags`: bit 5 (0x20)=BT.709, bit 6 (0x40)=Full range (from 30B header flags)
/// - `prefer_d3d11`: non-zero to request D3D11 RGBA interop texture when D3D11VA is active
///
/// Return codes:
/// - `0`: frame produced in `*out`
/// - `1`: no frame yet (e.g. parameter set)
/// - `2`: recoverable stream error (corrupt packet / missing ref; decoder stays intact, caller should request IDR)
/// - `-1`: fatal / invalid argument error
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nyadesk_decoder_decode_yuv_ex(
    dec: *mut NyadeskDecoder,
    nal: *const u8,
    len: usize,
    codec_hint: u32,
    color_flags: u32,
    prefer_d3d11: u32,
    out: *mut NyadeskYuvFrameEx,
) -> c_int {
    clear_error();
    if !out.is_null() {
        unsafe { out.write(NyadeskYuvFrameEx::default()) };
    }
    if dec.is_null() || nal.is_null() || out.is_null() || len == 0 || len > i32::MAX as usize {
        set_error("invalid decoder, output pointer, or Annex-B packet");
        return -1;
    }
    let decoder = unsafe { &mut *dec };
    let annex_b = unsafe { std::slice::from_raw_parts(nal, len) };
    let hint = CodecHint::from_u32(codec_hint);
    match decoder.decode_yuv_ex(annex_b, hint, color_flags, prefer_d3d11 != 0) {
        Ok(Some(frame)) => {
            let (data, total_len) = if frame.data.is_empty() {
                (ptr::null_mut(), 0)
            } else {
                hand_out_decoded_buffer(frame.data)
            };
            let (d3d11_device, d3d11_texture, d3d11_slice, gpu_frame) = match frame.gpu_lease {
                Some(lease) => (
                    lease.d3d11_device,
                    lease.d3d11_texture,
                    lease.d3d11_slice,
                    lease.owner,
                ),
                None => (ptr::null_mut(), ptr::null_mut(), 0, ptr::null_mut()),
            };
            unsafe {
                out.write(NyadeskYuvFrameEx {
                    data,
                    len: total_len,
                    width: frame.width,
                    height: frame.height,
                    y_stride: frame.y_stride,
                    uv_stride: frame.uv_stride,
                    format: frame.format as u32,
                    uv_offset: frame.uv_offset,
                    v_offset: frame.v_offset,
                    color_matrix: frame.color_matrix as u32,
                    color_range: frame.color_range as u32,
                    d3d11_device,
                    d3d11_texture,
                    d3d11_slice,
                    gpu_frame,
                });
            }
            0
        }
        Ok(None) => 1,
        Err(DecodeError::Recoverable(error)) => {
            set_error(error);
            2
        }
        Err(error) => {
            set_error(error);
            -1
        }
    }
}

/// Legacy zero-CPU-CSC decode into packed NV12/I420 planes.
/// Returns 0 on produced frame, 1 for no frame, 2 for recoverable stream error, -1 on fatal error.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nyadesk_decoder_decode_yuv(
    dec: *mut NyadeskDecoder,
    nal: *const u8,
    len: usize,
    out: *mut NyadeskYuvFrame,
) -> c_int {
    clear_error();
    if !out.is_null() {
        unsafe { out.write(NyadeskYuvFrame::default()) };
    }
    if dec.is_null() || nal.is_null() || out.is_null() || len == 0 || len > i32::MAX as usize {
        set_error("invalid decoder, output pointer, or Annex-B packet");
        return -1;
    }
    let decoder = unsafe { &mut *dec };
    let annex_b = unsafe { std::slice::from_raw_parts(nal, len) };
    match decoder.decode_yuv_ex(annex_b, CodecHint::Auto, 0, false) {
        Ok(Some(frame)) => {
            let (data, total_len) = hand_out_decoded_buffer(frame.data);
            unsafe {
                out.write(NyadeskYuvFrame {
                    data,
                    len: total_len,
                    width: frame.width,
                    height: frame.height,
                    y_stride: frame.y_stride,
                    uv_stride: frame.uv_stride,
                    format: frame.format as u32,
                    uv_offset: frame.uv_offset,
                    v_offset: frame.v_offset,
                });
            }
            0
        }
        Ok(None) => 1,
        Err(DecodeError::Recoverable(error)) => {
            set_error(error);
            2
        }
        Err(error) => {
            set_error(error);
            -1
        }
    }
}

/// Decodes a complete Annex-B access unit or parameter-set packet into RGBA8.
/// Returns 0 for a produced frame, 1 for no frame, 2 for recoverable stream error, -1 on error.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nyadesk_decoder_decode(
    dec: *mut NyadeskDecoder,
    nal: *const u8,
    len: usize,
    width: u32,
    height: u32,
    out: *mut NyadeskDecodedFrame,
) -> c_int {
    clear_error();
    if !out.is_null() {
        unsafe { out.write(NyadeskDecodedFrame::default()) };
    }
    if dec.is_null() || nal.is_null() || out.is_null() || len == 0 || len > i32::MAX as usize {
        set_error("invalid decoder, output pointer, or Annex-B packet");
        return -1;
    }
    let decoder = unsafe { &mut *dec };
    let annex_b = unsafe { std::slice::from_raw_parts(nal, len) };
    let decoded = decoder.decode(annex_b, width, height);
    match decoded {
        Ok(Some(frame)) => {
            let (data, _) = hand_out_decoded_buffer(frame.rgba);
            unsafe {
                out.write(NyadeskDecodedFrame {
                    data,
                    width: frame.width,
                    height: frame.height,
                    stride: frame.stride,
                    pts_us: -1,
                });
            }
            0
        }
        Ok(None) => 1,
        Err(DecodeError::Recoverable(error)) => {
            set_error(error);
            2
        }
        Err(error) => {
            set_error(error);
            -1
        }
    }
}

/// Releases the frame's Rust-owned pixel buffer (returning it to the internal
/// buffer pool) and zeroes its fields.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nyadesk_decoded_frame_free(frame: *mut NyadeskDecodedFrame) {
    let Some(frame) = (unsafe { frame.as_mut() }) else {
        return;
    };
    let buffer = std::mem::take(frame);
    reclaim_decoded_buffer(buffer.data);
}

/// Releases an RGBA or YUV buffer returned by `nyadesk_decoder_decode*` back to
/// the internal frame buffer pool. The registered allocation length is used;
/// `len` is accepted only for ABI compatibility and is ignored, and pointers
/// this library did not hand out (or already reclaimed) are ignored.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nyadesk_free_rgba(data: *mut u8, _len: usize) {
    reclaim_decoded_buffer(data);
}

/// Destroys the decoder. NULL is accepted. Existing decoded frames keep their
/// own allocations and can be freed independently.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nyadesk_decoder_destroy(dec: *mut NyadeskDecoder) {
    if !dec.is_null() {
        drop(unsafe { Box::from_raw(dec) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CStr;
    use std::mem::MaybeUninit;

    use openh264::encoder::Encoder;
    use openh264::formats::YUVSlices;

    #[test]
    fn version_is_nul_terminated() {
        let s = unsafe { CStr::from_ptr(nyadesk_core_version()) };
        assert_eq!(s.to_str().unwrap(), crate::VERSION);
    }

    #[test]
    fn decoder_abi_allocates_rgba_and_clears_frame_on_free() {
        let mut encoder = Encoder::new().unwrap();
        let source = YUVSlices::new(
            (&[135; 1024], &[128; 256], &[128; 256]),
            (32, 32),
            (32, 16, 16),
        );
        let unit = encoder.encode(&source).unwrap().to_vec();
        // Exercise the portable backend directly, without the machine's
        // FFmpeg/graphics stack. Windows-specific recovery has its own test.
        let dec = Box::into_raw(Box::new(NyadeskDecoder {
            inner: DecoderImpl::Software(H264Decoder::new().unwrap()),
            hardware: false,
        }));
        let mut frame = MaybeUninit::uninit();
        let config: Vec<u8> = openh264::nal_units(&unit)
            .filter(|nal| {
                nal.iter()
                    .copied()
                    .find(|&byte| byte > 1)
                    .is_some_and(|byte| matches!(byte & 0x1f, 7 | 8))
            })
            .flatten()
            .copied()
            .collect();
        unsafe {
            assert!(!config.is_empty());
            assert_eq!(
                nyadesk_decoder_decode(
                    dec,
                    config.as_ptr(),
                    config.len(),
                    32,
                    32,
                    frame.as_mut_ptr()
                ),
                1
            );
            assert!((*frame.as_ptr()).data.is_null());
            assert_eq!(
                nyadesk_decoder_decode(dec, unit.as_ptr(), unit.len(), 32, 32, frame.as_mut_ptr()),
                0
            );
            let mut frame = frame.assume_init();
            assert_eq!(
                (frame.width, frame.height, frame.stride, frame.pts_us),
                (32, 32, 128, -1)
            );
            assert_ne!(*frame.data, 0);
            assert_eq!(*frame.data.add(3), 255);
            nyadesk_decoder_destroy(dec);
            nyadesk_decoded_frame_free(&mut frame);
            assert!(frame.data.is_null());
            assert_eq!(
                (frame.width, frame.height, frame.stride, frame.pts_us),
                (0, 0, 0, 0)
            );
            nyadesk_decoded_frame_free(&mut frame);
        }
    }

    #[test]
    fn decoder_yuv_ex_survives_corrupt_packet_without_permanent_fallback() {
        let dec = nyadesk_decoder_create();
        assert!(!dec.is_null());
        let corrupt = [0u8, 0, 0, 1, 0x41, 0xff, 0xee, 0xdd, 0xcc];
        let mut out = NyadeskYuvFrameEx::default();
        let rc = unsafe {
            nyadesk_decoder_decode_yuv_ex(dec, corrupt.as_ptr(), corrupt.len(), 2, 0, 0, &mut out)
        };
        // HEVC corrupt packet must NOT permanently degrade to H.264 OpenH264.
        #[cfg(windows)]
        {
            assert!(rc == 1 || rc == 2);
            assert_eq!(nyadesk_decoder_codec(dec), 2);
        }
        #[cfg(not(windows))]
        assert_eq!(rc, -1);
        unsafe {
            nyadesk_decoder_flush(dec);
            nyadesk_decoder_destroy(dec);
        }
    }

    #[cfg(not(windows))]
    #[test]
    fn portable_decoder_only_advertises_h264() {
        assert_eq!(nyadesk_decoder_supports_hevc(), 0);
    }

    #[cfg(windows)]
    #[test]
    fn decoder_can_switch_to_hevc_after_using_openh264() {
        assert_eq!(nyadesk_decoder_supports_hevc(), 1);
        let mut decoder = NyadeskDecoder {
            inner: DecoderImpl::Software(H264Decoder::new().unwrap()),
            hardware: false,
        };
        assert_eq!(decoder.codec_id(), CodecHint::H264 as c_int);
        let corrupt = [0, 0, 0, 1, 0x41, 0xff, 0xee, 0xdd, 0xcc];
        assert!(!matches!(
            decoder.decode_yuv_ex(&corrupt, CodecHint::Hevc, 0, false),
            Err(DecodeError::InitFailed(_))
        ));
        assert_eq!(decoder.codec_id(), CodecHint::Hevc as c_int);
    }

    #[test]
    fn last_error_is_thread_local() {
        let code = unsafe {
            nyadesk_decoder_decode(ptr::null_mut(), ptr::null(), 0, 0, 0, ptr::null_mut())
        };
        assert_eq!(code, -1);
        let error = unsafe { CStr::from_ptr(nyadesk_core_last_error()) };
        assert!(error.to_str().unwrap().contains("invalid"));
        assert!(
            std::thread::spawn(|| nyadesk_core_last_error().is_null())
                .join()
                .unwrap()
        );
    }

    #[test]
    fn decoded_buffer_free_uses_registered_length_not_caller_values() {
        // Above the 64 KiB pool threshold (decode/h264.rs) with a size no other
        // test uses, so re-acquiring it proves the full buffer was pooled.
        let len = 64 * 1024 + 12_345;
        // RGBA path: a deliberately bogus caller len (1, then usize::MAX)
        // must not change how the allocation is reclaimed.
        let buf = vec![7u8; len];
        let ptr = buf.as_ptr().cast_mut();
        let (data, handed_len) = hand_out_decoded_buffer(buf);
        assert_eq!((data, handed_len), (ptr, len));
        unsafe { nyadesk_free_rgba(data, 1) };
        assert!(!LIVE_DECODE_BUFFERS
            .lock()
            .unwrap()
            .contains_key(&(data as usize)));
        let reused = crate::decode::h264::acquire_frame_buffer(len);
        assert_eq!(reused.capacity(), len, "the full allocation must return to the pool");
        // Duplicate free of the same pointer is a no-op, never a double free.
        unsafe { nyadesk_free_rgba(data, usize::MAX) };
        drop(reused);

        // Frame struct path: tampered stride/height (whose product would
        // overflow) must not affect the deallocation size either.
        let buf = vec![9u8; len];
        let ptr = buf.as_ptr().cast_mut();
        let (data, _) = hand_out_decoded_buffer(buf);
        let mut frame = NyadeskDecodedFrame {
            data,
            width: 320,
            height: 64,
            stride: 1280,
            pts_us: -1,
        };
        frame.stride = u32::MAX - 15;
        frame.height = u32::MAX;
        unsafe { nyadesk_decoded_frame_free(&mut frame) };
        assert!(frame.data.is_null());
        assert!(!LIVE_DECODE_BUFFERS
            .lock()
            .unwrap()
            .contains_key(&(ptr as usize)));
        let reused = crate::decode::h264::acquire_frame_buffer(len);
        assert_eq!(reused.capacity(), len);

        // Pointers never handed out by this library are ignored untouched.
        let mut stack = [0xABu8; 16];
        unsafe {
            nyadesk_free_rgba(stack.as_mut_ptr(), stack.len());
            nyadesk_free_rgba(ptr::null_mut(), 16);
        }
        assert_eq!(stack, [0xABu8; 16]);
        let mut frame = NyadeskDecodedFrame {
            data: stack.as_mut_ptr(),
           ..Default::default()
        };
        unsafe { nyadesk_decoded_frame_free(&mut frame) };
        assert!(frame.data.is_null());
        assert_eq!(stack, [0xABu8; 16]);
    }
}
