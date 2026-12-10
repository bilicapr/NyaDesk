//! BGRA8 to 8-bit I420 and NV12 conversion (BT.601 and BT.709 limited-range),
//! with a persistent worker thread pool (zero per-frame OS thread spawning)
//! and reusable-buffer entry points to avoid multi-MB per-frame heap allocations.

use std::io::{Error, ErrorKind, Result};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Condvar, Mutex, OnceLock};

use crate::frame::{ColorRange, ColorSpace, Frame, FrameData};

const PARALLEL_PIXEL_THRESHOLD: usize = 256 * 256;

#[derive(Clone, Copy)]
struct YuvCoeffs {
    yr: i32,
    yg: i32,
    yb: i32,
    ur: i32,
    ug: i32,
    ub: i32,
    vr: i32,
    vg: i32,
    vb: i32,
}

const BT601_COEFFS: YuvCoeffs = YuvCoeffs {
    yr: 66,
    yg: 129,
    yb: 25,
    ur: -38,
    ug: -74,
    ub: 112,
    vr: 112,
    vg: -94,
    vb: -18,
};

const BT709_COEFFS: YuvCoeffs = YuvCoeffs {
    yr: 47,
    yg: 157,
    yb: 16,
    ur: -26,
    ug: -86,
    ub: 112,
    vr: 112,
    vg: -102,
    vb: -10,
};

#[inline]
const fn coeffs_for(cs: ColorSpace) -> YuvCoeffs {
    match cs {
        ColorSpace::Bt601 => BT601_COEFFS,
        ColorSpace::Bt709 => BT709_COEFFS,
    }
}

/// Persistent fork-join worker pool for horizontal image bands.
/// Eliminates the ~1.9 ms/frame Windows OS thread spawn/teardown overhead
/// caused by calling `std::thread::scope` every frame.
struct BandPool {
    workers: usize,
    dispatch_lock: Mutex<()>,
    state: Mutex<PoolState>,
    wake: Condvar,
    done_lock: Mutex<()>,
    done_cv: Condvar,
    remaining: AtomicUsize,
}

struct PoolState {
    generation: u64,
    task_fn: Option<unsafe fn(*const (), usize)>,
    task_ctx: usize,
    band_count: usize,
}

impl BandPool {
    fn global() -> &'static Self {
        static POOL: OnceLock<&'static BandPool> = OnceLock::new();
        *POOL.get_or_init(|| {
            let total = std::thread::available_parallelism()
                .map(|n| n.get())
                .unwrap_or(1)
                .clamp(1, 8);
            // Calling thread executes band 0; spawn (total - 1) persistent helpers.
            let workers = total.saturating_sub(1);
            let pool: &'static BandPool = Box::leak(Box::new(Self {
                workers,
                dispatch_lock: Mutex::new(()),
                state: Mutex::new(PoolState {
                    generation: 0,
                    task_fn: None,
                    task_ctx: 0,
                    band_count: 0,
                }),
                wake: Condvar::new(),
                done_lock: Mutex::new(()),
                done_cv: Condvar::new(),
                remaining: AtomicUsize::new(0),
            }));
            for worker_idx in 0..workers {
                let band_id = worker_idx + 1;
                let _ = std::thread::Builder::new()
                    .name(format!("nyadesk-cvt-{band_id}"))
                    .spawn(move || pool.worker_loop(band_id));
            }
            pool
        })
    }

    fn max_bands(&self) -> usize {
        self.workers + 1
    }

    fn worker_loop(&'static self, band_id: usize) {
        let mut seen_gen = 0u64;
        loop {
            let (task_fn, task_ctx, band_count) = {
                let mut state = self.state.lock().unwrap();
                while state.generation == seen_gen {
                    state = self.wake.wait(state).unwrap();
                }
                seen_gen = state.generation;
                (state.task_fn, state.task_ctx, state.band_count)
            };
            if band_id < band_count {
                if let Some(f) = task_fn {
                    // SAFETY: The dispatcher blocks until `remaining == 0` so
                    // `task_ctx` outlives this worker invocation.
                    unsafe { f(task_ctx as *const (), band_id) };
                }
                if self.remaining.fetch_sub(1, Ordering::AcqRel) == 1 {
                    let _g = self.done_lock.lock().unwrap();
                    self.done_cv.notify_one();
                }
            }
        }
    }

    /// Runs `f(band_index)` for `band_index in 0..bands` in parallel and blocks
    /// until every band finishes.
    fn run_bands<F: Fn(usize) + Sync>(&self, bands: usize, f: F) {
        let bands = bands.min(self.max_bands());
        if bands <= 1 {
            if bands == 1 {
                f(0);
            }
            return;
        }
        unsafe fn trampoline<F: Fn(usize) + Sync>(ctx: *const (), band: usize) {
            let f = unsafe { &*(ctx as *const F) };
            f(band);
        }

        let _serial = self.dispatch_lock.lock().unwrap();
        let helper_count = bands - 1;
        self.remaining.store(helper_count, Ordering::Release);
        {
            let mut state = self.state.lock().unwrap();
            state.task_fn = Some(trampoline::<F>);
            state.task_ctx = (&f as *const F) as usize;
            state.band_count = bands;
            state.generation = state.generation.wrapping_add(1);
            self.wake.notify_all();
        }

        // Execute band 0 on the calling thread while helpers run bands 1..bands.
        f(0);

        if self.remaining.load(Ordering::Acquire) != 0 {
            let mut done = self.done_lock.lock().unwrap();
            while self.remaining.load(Ordering::Acquire) != 0 {
                done = self.done_cv.wait(done).unwrap();
            }
        }
        // Clear function pointer before returning so no dangling context remains.
        let mut state = self.state.lock().unwrap();
        state.task_fn = None;
        state.task_ctx = 0;
        state.band_count = 0;
    }
}

/// Resizes `buf` to `len` without zero-initializing newly exposed bytes.
/// Caller MUST overwrite every byte in `buf[..len]` before reading.
#[inline]
fn resize_uninit(buf: &mut Vec<u8>, len: usize) {
    if buf.capacity() < len {
        buf.clear();
        buf.reserve_exact(len);
    }
    // SAFETY: `u8` has no drop glue or validity invariants beyond initialization,
    // and every byte in `0..len` is overwritten by the conversion pass.
    unsafe {
        buf.set_len(len);
    }
}

#[derive(Clone, Copy)]
struct MutPtr(*mut u8);
unsafe impl Send for MutPtr {}
unsafe impl Sync for MutPtr {}

impl MutPtr {
    #[inline]
    unsafe fn add(self, offset: usize) -> *mut u8 {
        unsafe { self.0.add(offset) }
    }
}

fn validate_bgra(frame: &Frame) -> Result<(usize, usize, usize, &[u8])> {
    let FrameData::Bgra { stride, pixels } = &frame.data else {
        return Err(invalid("BGRA input required"));
    };
    let (width, height) = (frame.width as usize, frame.height as usize);
    let row_bytes = width
        .checked_mul(4)
        .ok_or_else(|| invalid("BGRA row overflows"))?;
    if width == 0 || height == 0 || *stride < row_bytes {
        return Err(invalid("invalid BGRA dimensions or stride"));
    }
    let needed = (height - 1)
        .checked_mul(*stride)
        .and_then(|offset| offset.checked_add(row_bytes))
        .ok_or_else(|| invalid("BGRA size overflows"))?;
    if pixels.len() < needed {
        return Err(invalid("BGRA buffer is shorter than its declared layout"));
    }
    Ok((width, height, *stride, pixels.as_slice()))
}

/// Converts a top-down BGRA frame to limited-range BT.601 I420 without reading
/// row padding. The last row or column contributes only its existing pixels to
/// each chroma sample.
pub fn bgra_to_i420(frame: &Frame) -> Result<Frame> {
    let (width, height, src_stride, pixels) = validate_bgra(frame)?;
    let chroma_width = width.div_ceil(2);
    let chroma_height = height.div_ceil(2);
    let mut y = Vec::new();
    let mut u = Vec::new();
    let mut v = Vec::new();
    resize_uninit(&mut y, width * height);
    resize_uninit(&mut u, chroma_width * chroma_height);
    resize_uninit(&mut v, chroma_width * chroma_height);

    let pool = BandPool::global();
    let threads = if width * height >= PARALLEL_PIXEL_THRESHOLD {
        pool.max_bands().min(chroma_height)
    } else {
        1
    };
    let chroma_rows_per_band = chroma_height.div_ceil(threads);
    let luma_rows_per_band = chroma_rows_per_band * 2;
    let y_ptr = MutPtr(y.as_mut_ptr());
    let u_ptr = MutPtr(u.as_mut_ptr());
    let v_ptr = MutPtr(v.as_mut_ptr());
    let coeffs = coeffs_for(ColorSpace::Bt601);

    pool.run_bands(threads, |band| {
        let cy0 = band * chroma_rows_per_band;
        if cy0 >= chroma_height {
            return;
        }
        let cy1 = (cy0 + chroma_rows_per_band).min(chroma_height);
        let c_rows = cy1 - cy0;
        let y0 = cy0 * 2;
        let y1 = (y0 + luma_rows_per_band).min(height);
        let l_rows = y1 - y0;
        // SAFETY: Each band writes a disjoint range of rows.
        let (y_chunk, u_chunk, v_chunk) = unsafe {
            (
                std::slice::from_raw_parts_mut(y_ptr.add(y0 * width), l_rows * width),
                std::slice::from_raw_parts_mut(
                    u_ptr.add(cy0 * chroma_width),
                    c_rows * chroma_width,
                ),
                std::slice::from_raw_parts_mut(
                    v_ptr.add(cy0 * chroma_width),
                    c_rows * chroma_width,
                ),
            )
        };
        convert_i420_band(
            pixels, src_stride, width, height, cy0, cy1, y_chunk, u_chunk, v_chunk, coeffs,
        );
    });

    Ok(Frame {
        width: frame.width,
        height: frame.height,
        screen: frame.screen,
        pts_us: frame.pts_us,
        seq: frame.seq,
        color_space: ColorSpace::Bt601,
        color_range: ColorRange::Limited,
        data: FrameData::I420 {
            strides: [width, chroma_width, chroma_width],
            planes: [y, u, v],
        },
    })
}

/// Converts and optionally downscales a BGRA frame directly into caller-owned
/// I420 plane buffers (used by software OpenH264 fallback to avoid double
/// BGRA→NV12→I420 conversion and per-frame allocations).
pub fn bgra_to_i420_scaled_into(
    frame: &Frame,
    dst_width: u32,
    dst_height: u32,
    color_space: ColorSpace,
    y_buf: &mut Vec<u8>,
    u_buf: &mut Vec<u8>,
    v_buf: &mut Vec<u8>,
) -> Result<()> {
    let (src_w, src_h, src_stride, pixels) = validate_bgra(frame)?;
    let (dst_w, dst_h) = (dst_width as usize, dst_height as usize);
    if dst_w == 0 || dst_h == 0 || dst_w % 2 != 0 || dst_h % 2 != 0 {
        return Err(invalid("I420 scaled requires positive, even output dimensions"));
    }
    let chroma_w = dst_w / 2;
    let chroma_h = dst_h / 2;
    resize_uninit(y_buf, dst_w * dst_h);
    resize_uninit(u_buf, chroma_w * chroma_h);
    resize_uninit(v_buf, chroma_w * chroma_h);

    let same_size = (src_w, src_h) == (dst_w, dst_h);
    let cols: Vec<usize> = if same_size {
        Vec::new()
    } else {
        (0..dst_w)
            .map(|x| ((x as u64 * src_w as u64) / dst_w as u64) as usize * 4)
            .collect()
    };

    let pool = BandPool::global();
    let threads = if dst_w * dst_h >= PARALLEL_PIXEL_THRESHOLD {
        pool.max_bands().min(chroma_h)
    } else {
        1
    };
    let chroma_rows_per_band = chroma_h.div_ceil(threads);
    let y_ptr = MutPtr(y_buf.as_mut_ptr());
    let u_ptr = MutPtr(u_buf.as_mut_ptr());
    let v_ptr = MutPtr(v_buf.as_mut_ptr());
    let coeffs = coeffs_for(color_space);
    let cols_ref = cols.as_slice();

    pool.run_bands(threads, |band| {
        let cy0 = band * chroma_rows_per_band;
        if cy0 >= chroma_h {
            return;
        }
        let cy1 = (cy0 + chroma_rows_per_band).min(chroma_h);
        let c_rows = cy1 - cy0;
        let (y_chunk, u_chunk, v_chunk) = unsafe {
            (
                std::slice::from_raw_parts_mut(y_ptr.add(cy0 * 2 * dst_w), c_rows * 2 * dst_w),
                std::slice::from_raw_parts_mut(u_ptr.add(cy0 * chroma_w), c_rows * chroma_w),
                std::slice::from_raw_parts_mut(v_ptr.add(cy0 * chroma_w), c_rows * chroma_w),
            )
        };
        if same_size {
            convert_i420_band(
                pixels, src_stride, dst_w, dst_h, cy0, cy1, y_chunk, u_chunk, v_chunk, coeffs,
            );
        } else {
            convert_i420_band_scaled(
                pixels, src_stride, src_h, dst_w, dst_h, cols_ref, cy0, cy1, y_chunk, u_chunk,
                v_chunk, coeffs,
            );
        }
    });
    Ok(())
}

/// Converts and optionally downscales a BGRA frame directly to NV12 in one
/// parallel pass using the persistent worker pool.
pub fn bgra_to_nv12_scaled(frame: &Frame, dst_width: u32, dst_height: u32) -> Result<Frame> {
    let color_space = ColorSpace::for_dimensions(dst_width, dst_height);
    let mut y = Vec::new();
    let mut uv = Vec::new();
    bgra_to_nv12_scaled_into(frame, dst_width, dst_height, color_space, &mut y, &mut uv)?;
    let dst_w = dst_width as usize;
    Ok(Frame {
        width: dst_width,
        height: dst_height,
        screen: frame.screen,
        pts_us: frame.pts_us,
        seq: frame.seq,
        color_space,
        color_range: ColorRange::Limited,
        data: FrameData::Nv12 {
            y_stride: dst_w,
            uv_stride: dst_w,
            y,
            uv,
        },
    })
}

/// Buffer-reusing variant of [`bgra_to_nv12_scaled`] that avoids per-frame
/// multi-MB heap allocations and OS page zeroing.
pub fn bgra_to_nv12_scaled_into(
    frame: &Frame,
    dst_width: u32,
    dst_height: u32,
    color_space: ColorSpace,
    y_buf: &mut Vec<u8>,
    uv_buf: &mut Vec<u8>,
) -> Result<()> {
    let (src_w, src_h, src_stride, pixels) = validate_bgra(frame)?;
    let (dst_w, dst_h) = (dst_width as usize, dst_height as usize);
    if dst_w == 0 || dst_h == 0 || dst_w % 2 != 0 || dst_h % 2 != 0 {
        return Err(invalid("NV12 requires positive, even output dimensions"));
    }

    let chroma_h = dst_h / 2;
    resize_uninit(y_buf, dst_w * dst_h);
    resize_uninit(uv_buf, dst_w * chroma_h);

    let same_size = (src_w, src_h) == (dst_w, dst_h);
    let cols: Vec<usize> = if same_size {
        Vec::new()
    } else {
        (0..dst_w)
            .map(|x| ((x as u64 * src_w as u64) / dst_w as u64) as usize * 4)
            .collect()
    };

    let pool = BandPool::global();
    let threads = if dst_w * dst_h >= PARALLEL_PIXEL_THRESHOLD {
        pool.max_bands().min(chroma_h)
    } else {
        1
    };

    let cols_ref = cols.as_slice();
    let chroma_rows_per_band = chroma_h.div_ceil(threads);
    let y_ptr = MutPtr(y_buf.as_mut_ptr());
    let uv_ptr = MutPtr(uv_buf.as_mut_ptr());
    let coeffs = coeffs_for(color_space);

    pool.run_bands(threads, |band| {
        let cy0 = band * chroma_rows_per_band;
        if cy0 >= chroma_h {
            return;
        }
        let cy1 = (cy0 + chroma_rows_per_band).min(chroma_h);
        let c_rows = cy1 - cy0;
        let (y_chunk, uv_chunk) = unsafe {
            (
                std::slice::from_raw_parts_mut(y_ptr.add(cy0 * 2 * dst_w), c_rows * 2 * dst_w),
                std::slice::from_raw_parts_mut(uv_ptr.add(cy0 * dst_w), c_rows * dst_w),
            )
        };
        if same_size {
            convert_nv12_band_1to1(pixels, src_stride, dst_w, cy0, cy1, y_chunk, uv_chunk, coeffs);
        } else {
            convert_nv12_band_scaled(
                pixels, src_stride, src_h, dst_w, dst_h, cols_ref, cy0, cy1, y_chunk, uv_chunk,
                coeffs,
            );
        }
    });
    Ok(())
}

/// Converts an NV12 frame into I420 (parallelized across the persistent pool).
pub fn nv12_to_i420(frame: &Frame) -> Result<Frame> {
    let mut y_out = Vec::new();
    let mut u_out = Vec::new();
    let mut v_out = Vec::new();
    nv12_to_i420_into(frame, &mut y_out, &mut u_out, &mut v_out)?;
    let width = frame.width as usize;
    let chroma_w = width / 2;
    Ok(Frame {
        width: frame.width,
        height: frame.height,
        screen: frame.screen,
        pts_us: frame.pts_us,
        seq: frame.seq,
        color_space: frame.color_space,
        color_range: frame.color_range,
        data: FrameData::I420 {
            strides: [width, chroma_w, chroma_w],
            planes: [y_out, u_out, v_out],
        },
    })
}

/// Buffer-reusing, parallel NV12 → I420 conversion for OpenH264 software fallback.
pub fn nv12_to_i420_into(
    frame: &Frame,
    y_out: &mut Vec<u8>,
    u_out: &mut Vec<u8>,
    v_out: &mut Vec<u8>,
) -> Result<()> {
    let FrameData::Nv12 {
        y_stride,
        uv_stride,
        y,
        uv,
    } = &frame.data
    else {
        return Err(invalid("NV12 input required"));
    };
    let (width, height) = (frame.width as usize, frame.height as usize);
    let chroma_w = width / 2;
    let chroma_h = height / 2;
    if width == 0
        || height == 0
        || *y_stride < width
        || *uv_stride < chroma_w * 2
        || y.len() < (*y_stride).saturating_mul(height)
        || uv.len() < (*uv_stride).saturating_mul(chroma_h)
    {
        return Err(invalid("invalid NV12 layout"));
    }

    resize_uninit(y_out, width * height);
    resize_uninit(u_out, chroma_w * chroma_h);
    resize_uninit(v_out, chroma_w * chroma_h);

    let y_s = *y_stride;
    let uv_s = *uv_stride;
    let pool = BandPool::global();
    let threads = if width * height >= PARALLEL_PIXEL_THRESHOLD {
        pool.max_bands().min(chroma_h.max(1))
    } else {
        1
    };
    let rows_per_band = chroma_h.div_ceil(threads);
    let y_dst = MutPtr(y_out.as_mut_ptr());
    let u_dst = MutPtr(u_out.as_mut_ptr());
    let v_dst = MutPtr(v_out.as_mut_ptr());

    pool.run_bands(threads, |band| {
        let cy0 = band * rows_per_band;
        if cy0 >= chroma_h {
            return;
        }
        let cy1 = (cy0 + rows_per_band).min(chroma_h);
        let y0 = cy0 * 2;
        let y1 = (cy1 * 2).min(height);

        // Copy luma rows
        unsafe {
            if y_s == width {
                std::ptr::copy_nonoverlapping(
                    y.as_ptr().add(y0 * width),
                    y_dst.add(y0 * width),
                    (y1 - y0) * width,
                );
            } else {
                for row in y0..y1 {
                    std::ptr::copy_nonoverlapping(
                        y.as_ptr().add(row * y_s),
                        y_dst.add(row * width),
                        width,
                    );
                }
            }
        }
        // De-interleave UV rows
        for row in cy0..cy1 {
            let src = &uv[row * uv_s..row * uv_s + chroma_w * 2];
            let (u_row, v_row) = unsafe {
                (
                    std::slice::from_raw_parts_mut(u_dst.add(row * chroma_w), chroma_w),
                    std::slice::from_raw_parts_mut(v_dst.add(row * chroma_w), chroma_w),
                )
            };
            for (pair, (u_slot, v_slot)) in src
                .as_chunks::<2>()
                .0
                .iter()
                .zip(u_row.iter_mut().zip(v_row.iter_mut()))
            {
                *u_slot = pair[0];
                *v_slot = pair[1];
            }
        }
    });
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn convert_i420_band(
    pixels: &[u8],
    stride: usize,
    width: usize,
    height: usize,
    cy0: usize,
    cy1: usize,
    y_out: &mut [u8],
    u_out: &mut [u8],
    v_out: &mut [u8],
    c: YuvCoeffs,
) {
    let row_bytes = width * 4;
    let chroma_width = width.div_ceil(2);
    for cy in cy0..cy1 {
        let local_cy = cy - cy0;
        let top_idx = 2 * cy;
        let bottom_idx = (top_idx + 1).min(height - 1);
        let top = &pixels[top_idx * stride..top_idx * stride + row_bytes];
        let bottom = &pixels[bottom_idx * stride..bottom_idx * stride + row_bytes];

        let y_top = &mut y_out[(local_cy * 2) * width..(local_cy * 2 + 1) * width];
        for (pixel, luma) in top.as_chunks::<4>().0.iter().zip(y_top.iter_mut()) {
            let (b, g, r) = (i32::from(pixel[0]), i32::from(pixel[1]), i32::from(pixel[2]));
            *luma = (((c.yr * r + c.yg * g + c.yb * b + 128) >> 8) + 16) as u8;
        }
        if top_idx + 1 < height {
            let y_bot = &mut y_out[(local_cy * 2 + 1) * width..(local_cy * 2 + 2) * width];
            for (pixel, luma) in bottom.as_chunks::<4>().0.iter().zip(y_bot.iter_mut()) {
                let (b, g, r) = (i32::from(pixel[0]), i32::from(pixel[1]), i32::from(pixel[2]));
                *luma = (((c.yr * r + c.yg * g + c.yb * b + 128) >> 8) + 16) as u8;
            }
        }
        let u_row = &mut u_out[local_cy * chroma_width..(local_cy + 1) * chroma_width];
        let v_row = &mut v_out[local_cy * chroma_width..(local_cy + 1) * chroma_width];
        for (cx, (a, b)) in top.chunks(8).zip(bottom.chunks(8)).enumerate() {
            let a_right = &a[a.len() - 4..];
            let b_right = &b[b.len() - 4..];
            let blue = sum_channel(a, a_right, b, b_right, 0);
            let green = sum_channel(a, a_right, b, b_right, 1);
            let red = sum_channel(a, a_right, b, b_right, 2);
            u_row[cx] = (((c.ur * red + c.ug * green + c.ub * blue + 512) >> 10) + 128) as u8;
            v_row[cx] = (((c.vr * red + c.vg * green + c.vb * blue + 512) >> 10) + 128) as u8;
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn convert_i420_band_scaled(
    pixels: &[u8],
    stride: usize,
    src_h: usize,
    dst_w: usize,
    dst_h: usize,
    cols: &[usize],
    cy0: usize,
    cy1: usize,
    y_out: &mut [u8],
    u_out: &mut [u8],
    v_out: &mut [u8],
    c: YuvCoeffs,
) {
    let chroma_w = dst_w / 2;
    for cy in cy0..cy1 {
        let local_cy = cy - cy0;
        let sy0 = ((cy * 2) as u64 * src_h as u64 / dst_h as u64) as usize;
        let sy1 = ((cy * 2 + 1) as u64 * src_h as u64 / dst_h as u64) as usize;
        let top = &pixels[sy0 * stride..];
        let bot = &pixels[sy1 * stride..];
        let (y_top, y_bot) =
            y_out[(local_cy * 2) * dst_w..(local_cy * 2 + 2) * dst_w].split_at_mut(dst_w);
        let u_row = &mut u_out[local_cy * chroma_w..(local_cy + 1) * chroma_w];
        let v_row = &mut v_out[local_cy * chroma_w..(local_cy + 1) * chroma_w];

        for cx in 0..chroma_w {
            let x = cx * 2;
            let o0 = cols[x];
            let o1 = cols[x + 1];
            let (b00, g00, r00) = (
                i32::from(top[o0]),
                i32::from(top[o0 + 1]),
                i32::from(top[o0 + 2]),
            );
            let (b01, g01, r01) = (
                i32::from(top[o1]),
                i32::from(top[o1 + 1]),
                i32::from(top[o1 + 2]),
            );
            let (b10, g10, r10) = (
                i32::from(bot[o0]),
                i32::from(bot[o0 + 1]),
                i32::from(bot[o0 + 2]),
            );
            let (b11, g11, r11) = (
                i32::from(bot[o1]),
                i32::from(bot[o1 + 1]),
                i32::from(bot[o1 + 2]),
            );

            y_top[x] = (((c.yr * r00 + c.yg * g00 + c.yb * b00 + 128) >> 8) + 16) as u8;
            y_top[x + 1] = (((c.yr * r01 + c.yg * g01 + c.yb * b01 + 128) >> 8) + 16) as u8;
            y_bot[x] = (((c.yr * r10 + c.yg * g10 + c.yb * b10 + 128) >> 8) + 16) as u8;
            y_bot[x + 1] = (((c.yr * r11 + c.yg * g11 + c.yb * b11 + 128) >> 8) + 16) as u8;

            let b = b00 + b01 + b10 + b11;
            let g = g00 + g01 + g10 + g11;
            let r = r00 + r01 + r10 + r11;
            u_row[cx] = (((c.ur * r + c.ug * g + c.ub * b + 512) >> 10) + 128) as u8;
            v_row[cx] = (((c.vr * r + c.vg * g + c.vb * b + 512) >> 10) + 128) as u8;
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn convert_nv12_band_1to1(
    pixels: &[u8],
    stride: usize,
    width: usize,
    cy0: usize,
    cy1: usize,
    y_out: &mut [u8],
    uv_out: &mut [u8],
    c: YuvCoeffs,
) {
    let row_bytes = width * 4;
    for cy in cy0..cy1 {
        let local_cy = cy - cy0;
        let top = &pixels[(cy * 2) * stride..(cy * 2) * stride + row_bytes];
        let bot = &pixels[(cy * 2 + 1) * stride..(cy * 2 + 1) * stride + row_bytes];
        let (y_top, y_bot) =
            y_out[(local_cy * 2) * width..(local_cy * 2 + 2) * width].split_at_mut(width);
        let uv_row = &mut uv_out[local_cy * width..(local_cy + 1) * width];

        for (((tp, bp), (yt, yb)), uv) in top
            .as_chunks::<8>()
            .0
            .iter()
            .zip(bot.as_chunks::<8>().0.iter())
            .zip(
                y_top
                    .as_chunks_mut::<2>()
                    .0
                    .iter_mut()
                    .zip(y_bot.as_chunks_mut::<2>().0.iter_mut()),
            )
            .zip(uv_row.as_chunks_mut::<2>().0.iter_mut())
        {
            let (b00, g00, r00) = (i32::from(tp[0]), i32::from(tp[1]), i32::from(tp[2]));
            let (b01, g01, r01) = (i32::from(tp[4]), i32::from(tp[5]), i32::from(tp[6]));
            let (b10, g10, r10) = (i32::from(bp[0]), i32::from(bp[1]), i32::from(bp[2]));
            let (b11, g11, r11) = (i32::from(bp[4]), i32::from(bp[5]), i32::from(bp[6]));

            yt[0] = (((c.yr * r00 + c.yg * g00 + c.yb * b00 + 128) >> 8) + 16) as u8;
            yt[1] = (((c.yr * r01 + c.yg * g01 + c.yb * b01 + 128) >> 8) + 16) as u8;
            yb[0] = (((c.yr * r10 + c.yg * g10 + c.yb * b10 + 128) >> 8) + 16) as u8;
            yb[1] = (((c.yr * r11 + c.yg * g11 + c.yb * b11 + 128) >> 8) + 16) as u8;

            let b = b00 + b01 + b10 + b11;
            let g = g00 + g01 + g10 + g11;
            let r = r00 + r01 + r10 + r11;
            uv[0] = (((c.ur * r + c.ug * g + c.ub * b + 512) >> 10) + 128) as u8;
            uv[1] = (((c.vr * r + c.vg * g + c.vb * b + 512) >> 10) + 128) as u8;
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn convert_nv12_band_scaled(
    pixels: &[u8],
    stride: usize,
    src_h: usize,
    dst_w: usize,
    dst_h: usize,
    cols: &[usize],
    cy0: usize,
    cy1: usize,
    y_out: &mut [u8],
    uv_out: &mut [u8],
    c: YuvCoeffs,
) {
    let pairs = dst_w / 2;
    for cy in cy0..cy1 {
        let local_cy = cy - cy0;
        let sy0 = ((cy * 2) as u64 * src_h as u64 / dst_h as u64) as usize;
        let sy1 = ((cy * 2 + 1) as u64 * src_h as u64 / dst_h as u64) as usize;
        let top = &pixels[sy0 * stride..];
        let bot = &pixels[sy1 * stride..];
        let (y_top, y_bot) =
            y_out[(local_cy * 2) * dst_w..(local_cy * 2 + 2) * dst_w].split_at_mut(dst_w);
        let uv_row = &mut uv_out[local_cy * dst_w..(local_cy + 1) * dst_w];

        for cx in 0..pairs {
            let x = cx * 2;
            let o0 = cols[x];
            let o1 = cols[x + 1];
            let (b00, g00, r00) = (
                i32::from(top[o0]),
                i32::from(top[o0 + 1]),
                i32::from(top[o0 + 2]),
            );
            let (b01, g01, r01) = (
                i32::from(top[o1]),
                i32::from(top[o1 + 1]),
                i32::from(top[o1 + 2]),
            );
            let (b10, g10, r10) = (
                i32::from(bot[o0]),
                i32::from(bot[o0 + 1]),
                i32::from(bot[o0 + 2]),
            );
            let (b11, g11, r11) = (
                i32::from(bot[o1]),
                i32::from(bot[o1 + 1]),
                i32::from(bot[o1 + 2]),
            );

            y_top[x] = (((c.yr * r00 + c.yg * g00 + c.yb * b00 + 128) >> 8) + 16) as u8;
            y_top[x + 1] = (((c.yr * r01 + c.yg * g01 + c.yb * b01 + 128) >> 8) + 16) as u8;
            y_bot[x] = (((c.yr * r10 + c.yg * g10 + c.yb * b10 + 128) >> 8) + 16) as u8;
            y_bot[x + 1] = (((c.yr * r11 + c.yg * g11 + c.yb * b11 + 128) >> 8) + 16) as u8;

            let b = b00 + b01 + b10 + b11;
            let g = g00 + g01 + g10 + g11;
            let r = r00 + r01 + r10 + r11;
            uv_row[x] = (((c.ur * r + c.ug * g + c.ub * b + 512) >> 10) + 128) as u8;
            uv_row[x + 1] = (((c.vr * r + c.vg * g + c.vb * b + 512) >> 10) + 128) as u8;
        }
    }
}

#[inline]
fn sum_channel(a: &[u8], b: &[u8], c: &[u8], d: &[u8], channel: usize) -> i32 {
    i32::from(a[channel]) + i32::from(b[channel]) + i32::from(c[channel]) + i32::from(d[channel])
}

fn invalid(message: &'static str) -> Error {
    Error::new(ErrorKind::InvalidInput, message)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn padded_odd_frame_preserves_edges_and_metadata() {
        let mut pixels = vec![255; 44]; // 3x3, 16-byte stride, no padding on the final row.
        for (y, row) in pixels.chunks_mut(16).enumerate() {
            for (x, pixel) in row[..12].as_chunks_mut::<4>().0.iter_mut().enumerate() {
                pixel.copy_from_slice(if (x, y) == (2, 2) {
                    &[0, 0, 255, 0]
                } else {
                    &[0; 4]
                });
            }
        }
        let frame = Frame {
            width: 3,
            height: 3,
            screen: 1,
            pts_us: 42,
            seq: 9,
            color_space: ColorSpace::Bt601,
            color_range: ColorRange::Limited,
            data: FrameData::Bgra { stride: 16, pixels },
        };
        let output = bgra_to_i420(&frame).unwrap();
        assert_eq!(
            (
                output.width,
                output.height,
                output.screen,
                output.pts_us,
                output.seq
            ),
            (3, 3, 1, 42, 9)
        );
        let FrameData::I420 {
            strides,
            planes: [y, u, v],
        } = output.data
        else {
            panic!("expected I420")
        };
        assert_eq!(strides, [3, 2, 2]);
        assert_eq!(y, [16, 16, 16, 16, 16, 16, 16, 16, 82]);
        assert_eq!(u, [128, 128, 128, 90]);
        assert_eq!(v, [128, 128, 128, 240]);
    }

    #[test]
    fn rejects_truncated_bgra() {
        let frame = Frame {
            width: 2,
            height: 2,
            screen: 0,
            pts_us: 0,
            seq: 0,
            color_space: ColorSpace::Bt601,
            color_range: ColorRange::Limited,
            data: FrameData::Bgra {
                stride: 12,
                pixels: vec![0; 19],
            },
        };
        assert_eq!(
            bgra_to_i420(&frame).unwrap_err().kind(),
            ErrorKind::InvalidInput
        );
    }

    #[test]
    fn bt709_nv12_and_i420_reuse_buffers_preserve_neutral_gray() {
        let w = 640u32;
        let h = 480u32;
        let pixels = vec![255u8; (w * h * 4) as usize];
        let frame = Frame {
            width: w,
            height: h,
            screen: 0,
            pts_us: 0,
            seq: 1,
            color_space: ColorSpace::Bt709,
            color_range: ColorRange::Limited,
            data: FrameData::Bgra {
                stride: (w * 4) as usize,
                pixels,
            },
        };
        let mut y = Vec::new();
        let mut uv = Vec::new();
        bgra_to_nv12_scaled_into(&frame, w, h, ColorSpace::Bt709, &mut y, &mut uv).unwrap();
        assert_eq!(y[0], 235);
        assert_eq!((uv[0], uv[1]), (128, 128));

        let nv12 = Frame {
            width: w,
            height: h,
            screen: 0,
            pts_us: 0,
            seq: 1,
            color_space: ColorSpace::Bt709,
            color_range: ColorRange::Limited,
            data: FrameData::Nv12 {
                y_stride: w as usize,
                uv_stride: w as usize,
                y,
                uv,
            },
        };
        let i420 = nv12_to_i420(&nv12).unwrap();
        let FrameData::I420 {
            planes: [iy, iu, iv],
            ..
        } = i420.data
        else {
            panic!("expected I420");
        };
        assert_eq!((iy[0], iu[0], iv[0]), (235, 128, 128));
    }
}
