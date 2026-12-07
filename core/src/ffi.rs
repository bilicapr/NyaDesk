//! Stable C interface. All buffers returned by the decoder are owned by Rust.

use std::cell::RefCell;
use std::ffi::{CString, c_char, c_int};
use std::ptr;

use crate::decode::h264::{DecodedFrame, DecodedYuvFrame, H264Decoder};

enum DecoderImpl {
    #[cfg(windows)]
    Hardware(crate::decode::ffmpeg::FfmpegDecoder),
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
    fn decode(&mut self, annex_b: &[u8], _width: u32, _height: u32) -> std::io::Result<Option<DecodedFrame>> {
        let first = match &mut self.inner {
            #[cfg(windows)]
            DecoderImpl::Hardware(decoder) => {
                let res = decoder.decode(annex_b).map_err(|error| {
                    std::io::Error::new(std::io::ErrorKind::Other, error)
                });
                if res.is_ok() {
                    self.hardware = decoder.is_hardware();
                }
                res
            }
            DecoderImpl::Software(decoder) => return decoder.decode(annex_b),
        };
        #[cfg(windows)]
        {
            match first {
                Ok(frame) => Ok(frame),
                Err(_) => {
                    let decoder = H264Decoder::new().map_err(|error| {
                        std::io::Error::new(std::io::ErrorKind::Other, error.to_string())
                    })?;
                    self.inner = DecoderImpl::Software(decoder);
                    self.hardware = false;
                    match &mut self.inner {
                        DecoderImpl::Software(decoder) => decoder.decode(annex_b),
                        #[allow(unreachable_patterns)]
                        _ => Ok(None),
                    }
                }
            }
        }
        #[cfg(not(windows))]
        {
            let _ = first;
            Ok(None)
        }
    }

    fn decode_yuv(&mut self, annex_b: &[u8]) -> std::io::Result<Option<DecodedYuvFrame>> {
        let first = match &mut self.inner {
            #[cfg(windows)]
            DecoderImpl::Hardware(decoder) => {
                let res = decoder.decode_yuv(annex_b).map_err(|error| {
                    std::io::Error::new(std::io::ErrorKind::Other, error)
                });
                if res.is_ok() {
                    self.hardware = decoder.is_hardware();
                }
                res
            }
            DecoderImpl::Software(decoder) => return decoder.decode_yuv(annex_b),
        };
        #[cfg(windows)]
        {
            match first {
                Ok(frame) => Ok(frame),
                Err(_) => {
                    let decoder = H264Decoder::new().map_err(|error| {
                        std::io::Error::new(std::io::ErrorKind::Other, error.to_string())
                    })?;
                    self.inner = DecoderImpl::Software(decoder);
                    self.hardware = false;
                    match &mut self.inner {
                        DecoderImpl::Software(decoder) => decoder.decode_yuv(annex_b),
                        #[allow(unreachable_patterns)]
                        _ => Ok(None),
                    }
                }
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
            DecoderImpl::Hardware(decoder) => if decoder.is_hevc() { 2 } else { 1 },
            DecoderImpl::Software(_) => 1,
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
        // Hardware first (Media Foundation + D3D11 DXVA), software fallback.
        if let Ok(decoder) = crate::decode::ffmpeg::FfmpegDecoder::new() {
            return Box::into_raw(Box::new(NyadeskDecoder {
                inner: DecoderImpl::Hardware(decoder),
                hardware: true,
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

/// Returns 1 when the decoder runs on the GPU (FFmpeg D3D11VA),
/// 0 for the software decoder.
#[unsafe(no_mangle)]
pub extern "C" fn nyadesk_decoder_is_hardware(dec: *const NyadeskDecoder) -> c_int {
    if dec.is_null() {
        return 0;
    }
    let decoder = unsafe { &*dec };
    c_int::from(decoder.hardware)
}

/// Returns 1 for H.264, 2 for HEVC/H.265, 0 if null.
#[unsafe(no_mangle)]
pub extern "C" fn nyadesk_decoder_codec(dec: *const NyadeskDecoder) -> c_int {
    if dec.is_null() {
        return 0;
    }
    let decoder = unsafe { &*dec };
    decoder.codec_id()
}

/// Decodes an Annex-B access unit directly into packed NV12 or I420 planes
/// with zero CPU color conversion (ideal for GPU shader upload).
/// Returns 0 on produced frame, 1 for no frame, -1 on error.
/// Free `out.data` via `nyadesk_free_rgba(out.data, out.len)`.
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
    match decoder.decode_yuv(annex_b) {
        Ok(Some(frame)) => {
            let total_len = frame.data.len();
            let data = Box::into_raw(frame.data.into_boxed_slice()).cast::<u8>();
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
        Err(error) => {
            set_error(error);
            -1
        }
    }
}

/// Decodes a complete Annex-B access unit or parameter-set packet. Returns 0
/// for a produced frame, 1 for no frame and -1 on error. An Annex-B unit does
/// not carry the transport timestamp, so a produced frame's `pts_us` is -1.
///
/// # Safety
/// Non-null `dec` must be a live decoder from `nyadesk_decoder_create` with
/// exclusive access for this call. Non-null `nal` must point to `len` readable
/// bytes. Non-null `out` must be aligned, writable, and disjoint from the
/// other arguments. Free any previously returned frame in `out` before reuse.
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
            // A boxed slice preserves the exact size needed to free via the ABI.
            let data = Box::into_raw(frame.rgba.into_boxed_slice()).cast::<u8>();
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
        Err(error) => {
            set_error(error);
            -1
        }
    }
}

/// Releases the frame's Rust-owned pixel buffer and zeroes its fields. NULL is
/// accepted. The frame structure itself is owned by the caller.
///
/// # Safety
/// Non-null `frame` must be aligned, initialized, writable, and exclusively
/// accessible. Non-null `data` and the layout fields must come unmodified
/// from a successful decode. Each allocation must be released only once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nyadesk_decoded_frame_free(frame: *mut NyadeskDecodedFrame) {
    let Some(frame) = (unsafe { frame.as_mut() }) else {
        return;
    };
    let buffer = std::mem::take(frame);
    if !buffer.data.is_null() {
        let len = buffer.stride as usize * buffer.height as usize;
        let slice = ptr::slice_from_raw_parts_mut(buffer.data, len);
        drop(unsafe { Box::from_raw(slice) });
    }
}

/// Frees an RGBA buffer that [`nyadesk_decoder_decode`] returned without the
/// caller having copied it (e.g. handed to QImage with a cleanup hook).
///
/// # Safety
/// `data`/`len` must come unmodified from a successful decode and be released
/// exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn nyadesk_free_rgba(data: *mut u8, len: usize) {
    if !data.is_null() && len > 0 {
        drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(data, len)) });
    }
}

/// Destroys the decoder. NULL is accepted. Existing decoded frames keep their
/// own allocations and can be freed independently.
///
/// # Safety
/// A non-null `dec` must be a live decoder from `nyadesk_decoder_create` with
/// exclusive access. The caller must not use or destroy it again.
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

    use crate::encode::h264::H264Encoder;
    use crate::frame::{Frame, FrameData};

    #[test]
    fn version_is_nul_terminated() {
        let s = unsafe { CStr::from_ptr(nyadesk_core_version()) };
        assert_eq!(s.to_str().unwrap(), crate::VERSION);
    }

    #[test]
    fn decoder_abi_allocates_rgba_and_clears_frame_on_free() {
        let mut encoder = H264Encoder::new(500_000, 30).unwrap();
        let source = Frame {
            width: 32,
            height: 32,
            screen: 0,
            pts_us: 0,
            seq: 0,
            data: FrameData::I420 {
                strides: [32, 16, 16],
                planes: [vec![135; 1024], vec![128; 256], vec![128; 256]],
            },
        };
        let unit = encoder.encode(&source).unwrap().unwrap().annex_b;
        let dec = nyadesk_decoder_create();
        assert!(!dec.is_null());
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
                nyadesk_decoder_decode(dec, config.as_ptr(), config.len(), 32, 32, frame.as_mut_ptr()),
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
    fn decoder_yuv_abi_roundtrips_nv12_and_reports_codec() {
        use std::time::Instant;
        use crate::convert::bgra_to_nv12_scaled;

        let (w, h) = (1920u32, 1080u32);
        let bgra = Frame {
            width: w,
            height: h,
            screen: 0,
            pts_us: 0,
            seq: 0,
            data: FrameData::Bgra {
                stride: w as usize * 4,
                pixels: vec![120u8; w as usize * h as usize * 4],
            },
        };
        let t_conv = Instant::now();
        let mut nv12 = bgra_to_nv12_scaled(&bgra, w, h).unwrap();
        let conv_ms = t_conv.elapsed().as_secs_f64() * 1000.0;

        let mut encoder = H264Encoder::new(8_000_000, 60).unwrap();
        let dec = nyadesk_decoder_create();
        assert!(!dec.is_null());

        const N: u64 = 30;
        let t_enc = Instant::now();
        let mut units = Vec::with_capacity(N as usize);
        encoder.force_intra_frame();
        for i in 0..N {
            nv12.seq = i;
            nv12.pts_us = i * 16_666;
            if let Some(u) = encoder.encode(&nv12).unwrap() {
                if i == 0 {
                    assert!(u.keyframe && u.has_config, "IDR must include SPS/PPS");
                }
                units.push(u.annex_b);
            }
        }
        let enc_fps = N as f64 / t_enc.elapsed().as_secs_f64();

        let t_dec = Instant::now();
        let mut decoded_count = 0u32;
        for unit in &units {
            let mut yuv = NyadeskYuvFrame::default();
            let rc = unsafe { nyadesk_decoder_decode_yuv(dec, unit.as_ptr(), unit.len(), &mut yuv) };
            assert!(rc == 0 || rc == 1);
            if rc == 0 {
                assert!(!yuv.data.is_null());
                assert_eq!((yuv.width, yuv.height), (w, h));
                assert!(yuv.format == 1 || yuv.format == 2);
                decoded_count += 1;
                unsafe { nyadesk_free_rgba(yuv.data, yuv.len) };
            }
        }
        let dec_fps = decoded_count as f64 / t_dec.elapsed().as_secs_f64();
        let hw_enc = encoder.is_hardware();
        let hw_dec = nyadesk_decoder_is_hardware(dec) != 0;
        let codec_id = nyadesk_decoder_codec(dec);
        unsafe { nyadesk_decoder_destroy(dec) };

        assert!(decoded_count > 0);
        assert_eq!(codec_id, 1);
        eprintln!(
            "[bench 1080p] bgra->nv12={conv_ms:.2}ms | enc={enc_fps:.1} fps (hw={hw_enc}) | dec_yuv={dec_fps:.1} fps (hw={hw_dec})"
        );
    }

    #[test]
    fn last_error_is_thread_local() {
        let code =
            unsafe { nyadesk_decoder_decode(ptr::null_mut(), ptr::null(), 0, 0, 0, ptr::null_mut()) };
        assert_eq!(code, -1);
        let error = unsafe { CStr::from_ptr(nyadesk_core_last_error()) };
        assert!(error.to_str().unwrap().contains("invalid"));
        assert!(
            std::thread::spawn(|| nyadesk_core_last_error().is_null())
                .join()
                .unwrap()
        );
    }
}
