//! BGRA8 to 8-bit I420 and NV12 using limited-range BT.601, with parallel
//! row-band execution for high-resolution desktop frames.

use std::io::{Error, ErrorKind, Result};

use crate::frame::{Frame, FrameData};

const PARALLEL_PIXEL_THRESHOLD: usize = 256 * 256;

/// Converts a top-down BGRA frame without reading the row padding. The last
/// row or column contributes only its existing pixels to each chroma sample.
pub fn bgra_to_i420(frame: &Frame) -> Result<Frame> {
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

    let chroma_width = width.div_ceil(2);
    let chroma_height = height.div_ceil(2);
    let mut y = vec![0u8; width * height];
    let mut u = vec![0u8; chroma_width * chroma_height];
    let mut v = vec![0u8; chroma_width * chroma_height];

    let src_stride = *stride;
    let threads = if width * height >= PARALLEL_PIXEL_THRESHOLD {
        std::thread::available_parallelism()
            .map(|n| n.get())
            .unwrap_or(1)
            .clamp(1, 8)
            .min(chroma_height)
    } else {
        1
    };

    if threads <= 1 {
        convert_i420_band(
            pixels,
            src_stride,
            width,
            height,
            0,
            chroma_height,
            &mut y,
            &mut u,
            &mut v,
        );
    } else {
        let chroma_rows_per_band = chroma_height.div_ceil(threads);
        let luma_rows_per_band = chroma_rows_per_band * 2;
        std::thread::scope(|scope| {
            let mut y_rem = y.as_mut_slice();
            let mut u_rem = u.as_mut_slice();
            let mut v_rem = v.as_mut_slice();
            for band in 0..threads {
                let cy0 = band * chroma_rows_per_band;
                if cy0 >= chroma_height {
                    break;
                }
                let cy1 = (cy0 + chroma_rows_per_band).min(chroma_height);
                let c_rows = cy1 - cy0;
                let y0 = cy0 * 2;
                let y1 = (y0 + luma_rows_per_band).min(height);
                let l_rows = y1 - y0;

                let (y_chunk, y_rest) = y_rem.split_at_mut(l_rows * width);
                let (u_chunk, u_rest) = u_rem.split_at_mut(c_rows * chroma_width);
                let (v_chunk, v_rest) = v_rem.split_at_mut(c_rows * chroma_width);
                y_rem = y_rest;
                u_rem = u_rest;
                v_rem = v_rest;

                scope.spawn(move || {
                    convert_i420_band(
                        pixels, src_stride, width, height, cy0, cy1, y_chunk, u_chunk, v_chunk,
                    );
                });
            }
        });
    }

    Ok(Frame {
        width: frame.width,
        height: frame.height,
        screen: frame.screen,
        pts_us: frame.pts_us,
        seq: frame.seq,
        data: FrameData::I420 {
            strides: [width, chroma_width, chroma_width],
            planes: [y, u, v],
        },
    })
}

/// Converts and optionally downscales a BGRA frame directly to NV12 in one
/// multi-threaded pass (zero intermediate BGRA resize or I420 copy).
pub fn bgra_to_nv12_scaled(frame: &Frame, dst_width: u32, dst_height: u32) -> Result<Frame> {
    let FrameData::Bgra { stride, pixels } = &frame.data else {
        return Err(invalid("BGRA input required"));
    };
    let (src_w, src_h) = (frame.width as usize, frame.height as usize);
    let (dst_w, dst_h) = (dst_width as usize, dst_height as usize);
    if src_w == 0 || src_h == 0 || dst_w == 0 || dst_h == 0 || dst_w % 2 != 0 || dst_h % 2 != 0 {
        return Err(invalid("NV12 requires positive, even output dimensions"));
    }
    let row_bytes = src_w
        .checked_mul(4)
        .ok_or_else(|| invalid("BGRA row overflows"))?;
    if *stride < row_bytes {
        return Err(invalid("invalid BGRA stride"));
    }
    let needed = (src_h - 1)
        .checked_mul(*stride)
        .and_then(|offset| offset.checked_add(row_bytes))
        .ok_or_else(|| invalid("BGRA size overflows"))?;
    if pixels.len() < needed {
        return Err(invalid("BGRA buffer is shorter than its declared layout"));
    }

    let chroma_h = dst_h / 2;
    let mut y = vec![0u8; dst_w * dst_h];
    let mut uv = vec![0u8; dst_w * chroma_h];
    let src_stride = *stride;

    let same_size = (src_w, src_h) == (dst_w, dst_h);
    let cols: Vec<usize> = if same_size {
        Vec::new()
    } else {
        (0..dst_w)
            .map(|x| ((x as u64 * src_w as u64) / dst_w as u64) as usize * 4)
            .collect()
    };

    let threads = if dst_w * dst_h >= PARALLEL_PIXEL_THRESHOLD {
        std::thread::available_parallelism()
            .map(|n| n.get())
            .unwrap_or(1)
            .clamp(1, 8)
            .min(chroma_h)
    } else {
        1
    };

    let cols_ref = cols.as_slice();
    let chroma_rows_per_band = chroma_h.div_ceil(threads);
    std::thread::scope(|scope| {
        let mut y_rem = y.as_mut_slice();
        let mut uv_rem = uv.as_mut_slice();
        for band in 0..threads {
            let cy0 = band * chroma_rows_per_band;
            if cy0 >= chroma_h {
                break;
            }
            let cy1 = (cy0 + chroma_rows_per_band).min(chroma_h);
            let c_rows = cy1 - cy0;
            let (y_chunk, y_rest) = y_rem.split_at_mut(c_rows * 2 * dst_w);
            let (uv_chunk, uv_rest) = uv_rem.split_at_mut(c_rows * dst_w);
            y_rem = y_rest;
            uv_rem = uv_rest;

            scope.spawn(move || {
                if same_size {
                    convert_nv12_band_1to1(pixels, src_stride, dst_w, cy0, cy1, y_chunk, uv_chunk);
                } else {
                    convert_nv12_band_scaled(
                        pixels, src_stride, src_h, dst_w, dst_h, cols_ref, cy0, cy1, y_chunk,
                        uv_chunk,
                    );
                }
            });
        }
    });

    Ok(Frame {
        width: dst_width,
        height: dst_height,
        screen: frame.screen,
        pts_us: frame.pts_us,
        seq: frame.seq,
        data: FrameData::Nv12 {
            y_stride: dst_w,
            uv_stride: dst_w,
            y,
            uv,
        },
    })
}

/// Converts an NV12 frame into I420 (used only when software OpenH264 fallback
/// receives a GPU/NV12 frame).
pub fn nv12_to_i420(frame: &Frame) -> Result<Frame> {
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
    let mut y_out = vec![0u8; width * height];
    for row in 0..height {
        y_out[row * width..(row + 1) * width]
            .copy_from_slice(&y[row * *y_stride..row * *y_stride + width]);
    }
    let mut u_out = vec![0u8; chroma_w * chroma_h];
    let mut v_out = vec![0u8; chroma_w * chroma_h];
    for row in 0..chroma_h {
        let src = &uv[row * *uv_stride..row * *uv_stride + chroma_w * 2];
        let u_row = &mut u_out[row * chroma_w..(row + 1) * chroma_w];
        let v_row = &mut v_out[row * chroma_w..(row + 1) * chroma_w];
        for col in 0..chroma_w {
            u_row[col] = src[col * 2];
            v_row[col] = src[col * 2 + 1];
        }
    }
    Ok(Frame {
        width: frame.width,
        height: frame.height,
        screen: frame.screen,
        pts_us: frame.pts_us,
        seq: frame.seq,
        data: FrameData::I420 {
            strides: [width, chroma_w, chroma_w],
            planes: [y_out, u_out, v_out],
        },
    })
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
) {
    let row_bytes = width * 4;
    let chroma_width = width.div_ceil(2);
    for cy in cy0..cy1 {
        let local_cy = cy - cy0;
        let top_idx = 2 * cy;
        let bottom_idx = (top_idx + 1).min(height - 1);
        let top = &pixels[top_idx * stride..top_idx * stride + row_bytes];
        let bottom = &pixels[bottom_idx * stride..bottom_idx * stride + row_bytes];

        // Luma for top row
        let y_top = &mut y_out[(local_cy * 2) * width..(local_cy * 2 + 1) * width];
        for (pixel, luma) in top.as_chunks::<4>().0.iter().zip(y_top.iter_mut()) {
            let (b, g, r) = (i32::from(pixel[0]), i32::from(pixel[1]), i32::from(pixel[2]));
            *luma = (((66 * r + 129 * g + 25 * b + 128) >> 8) + 16) as u8;
        }
        // Luma for bottom row (if distinct)
        if top_idx + 1 < height {
            let y_bot = &mut y_out[(local_cy * 2 + 1) * width..(local_cy * 2 + 2) * width];
            for (pixel, luma) in bottom.as_chunks::<4>().0.iter().zip(y_bot.iter_mut()) {
                let (b, g, r) = (i32::from(pixel[0]), i32::from(pixel[1]), i32::from(pixel[2]));
                *luma = (((66 * r + 129 * g + 25 * b + 128) >> 8) + 16) as u8;
            }
        }
        // Chroma 2x2 average
        let u_row = &mut u_out[local_cy * chroma_width..(local_cy + 1) * chroma_width];
        let v_row = &mut v_out[local_cy * chroma_width..(local_cy + 1) * chroma_width];
        for (cx, (a, b)) in top.chunks(8).zip(bottom.chunks(8)).enumerate() {
            let a_right = &a[a.len() - 4..];
            let b_right = &b[b.len() - 4..];
            let blue = sum_channel(a, a_right, b, b_right, 0);
            let green = sum_channel(a, a_right, b, b_right, 1);
            let red = sum_channel(a, a_right, b, b_right, 2);
            u_row[cx] = (((-38 * red - 74 * green + 112 * blue + 512) >> 10) + 128) as u8;
            v_row[cx] = (((112 * red - 94 * green - 18 * blue + 512) >> 10) + 128) as u8;
        }
    }
}

fn convert_nv12_band_1to1(
    pixels: &[u8],
    stride: usize,
    width: usize,
    cy0: usize,
    cy1: usize,
    y_out: &mut [u8],
    uv_out: &mut [u8],
) {
    let row_bytes = width * 4;
    let pairs = width / 2;
    for cy in cy0..cy1 {
        let local_cy = cy - cy0;
        let top = &pixels[(cy * 2) * stride..(cy * 2) * stride + row_bytes];
        let bot = &pixels[(cy * 2 + 1) * stride..(cy * 2 + 1) * stride + row_bytes];
        let (y_top, y_bot) = y_out[(local_cy * 2) * width..(local_cy * 2 + 2) * width].split_at_mut(width);
        let uv_row = &mut uv_out[local_cy * width..(local_cy + 1) * width];

        for cx in 0..pairs {
            let o0 = cx * 8;
            let o1 = o0 + 4;
            let (b00, g00, r00) = (i32::from(top[o0]), i32::from(top[o0 + 1]), i32::from(top[o0 + 2]));
            let (b01, g01, r01) = (i32::from(top[o1]), i32::from(top[o1 + 1]), i32::from(top[o1 + 2]));
            let (b10, g10, r10) = (i32::from(bot[o0]), i32::from(bot[o0 + 1]), i32::from(bot[o0 + 2]));
            let (b11, g11, r11) = (i32::from(bot[o1]), i32::from(bot[o1 + 1]), i32::from(bot[o1 + 2]));

            let x = cx * 2;
            y_top[x] = (((66 * r00 + 129 * g00 + 25 * b00 + 128) >> 8) + 16) as u8;
            y_top[x + 1] = (((66 * r01 + 129 * g01 + 25 * b01 + 128) >> 8) + 16) as u8;
            y_bot[x] = (((66 * r10 + 129 * g10 + 25 * b10 + 128) >> 8) + 16) as u8;
            y_bot[x + 1] = (((66 * r11 + 129 * g11 + 25 * b11 + 128) >> 8) + 16) as u8;

            let b = b00 + b01 + b10 + b11;
            let g = g00 + g01 + g10 + g11;
            let r = r00 + r01 + r10 + r11;
            uv_row[x] = (((-38 * r - 74 * g + 112 * b + 512) >> 10) + 128) as u8;
            uv_row[x + 1] = (((112 * r - 94 * g - 18 * b + 512) >> 10) + 128) as u8;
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
) {
    let pairs = dst_w / 2;
    for cy in cy0..cy1 {
        let local_cy = cy - cy0;
        let sy0 = ((cy * 2) as u64 * src_h as u64 / dst_h as u64) as usize;
        let sy1 = ((cy * 2 + 1) as u64 * src_h as u64 / dst_h as u64) as usize;
        let top = &pixels[sy0 * stride..];
        let bot = &pixels[sy1 * stride..];
        let (y_top, y_bot) = y_out[(local_cy * 2) * dst_w..(local_cy * 2 + 2) * dst_w].split_at_mut(dst_w);
        let uv_row = &mut uv_out[local_cy * dst_w..(local_cy + 1) * dst_w];

        for cx in 0..pairs {
            let x = cx * 2;
            let o0 = cols[x];
            let o1 = cols[x + 1];
            let (b00, g00, r00) = (i32::from(top[o0]), i32::from(top[o0 + 1]), i32::from(top[o0 + 2]));
            let (b01, g01, r01) = (i32::from(top[o1]), i32::from(top[o1 + 1]), i32::from(top[o1 + 2]));
            let (b10, g10, r10) = (i32::from(bot[o0]), i32::from(bot[o0 + 1]), i32::from(bot[o0 + 2]));
            let (b11, g11, r11) = (i32::from(bot[o1]), i32::from(bot[o1 + 1]), i32::from(bot[o1 + 2]));

            y_top[x] = (((66 * r00 + 129 * g00 + 25 * b00 + 128) >> 8) + 16) as u8;
            y_top[x + 1] = (((66 * r01 + 129 * g01 + 25 * b01 + 128) >> 8) + 16) as u8;
            y_bot[x] = (((66 * r10 + 129 * g10 + 25 * b10 + 128) >> 8) + 16) as u8;
            y_bot[x + 1] = (((66 * r11 + 129 * g11 + 25 * b11 + 128) >> 8) + 16) as u8;

            let b = b00 + b01 + b10 + b11;
            let g = g00 + g01 + g10 + g11;
            let r = r00 + r01 + r10 + r11;
            uv_row[x] = (((-38 * r - 74 * g + 112 * b + 512) >> 10) + 128) as u8;
            uv_row[x + 1] = (((112 * r - 94 * g - 18 * b + 512) >> 10) + 128) as u8;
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
}
