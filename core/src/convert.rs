//! BGRA8 to 8-bit I420 using limited-range BT.601.

use std::io::{Error, ErrorKind, Result};

use crate::frame::{Frame, FrameData};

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
    let mut y = vec![0; width * height];
    let mut u = vec![0; chroma_width * chroma_height];
    let mut v = vec![0; chroma_width * chroma_height];

    for (source, dest) in pixels.chunks(*stride).zip(y.chunks_exact_mut(width)) {
        for (pixel, luma) in source[..row_bytes].as_chunks::<4>().0.iter().zip(dest) {
            let (b, g, r) = (
                i32::from(pixel[0]),
                i32::from(pixel[1]),
                i32::from(pixel[2]),
            );
            *luma = (((66 * r + 129 * g + 25 * b + 128) >> 8) + 16) as u8;
        }
    }

    for cy in 0..chroma_height {
        let top = 2 * cy;
        let bottom = (top + 1).min(height - 1);
        let top = &pixels[top * stride..][..row_bytes];
        let bottom = &pixels[bottom * stride..][..row_bytes];
        let chroma_row = cy * chroma_width;
        for (cx, (a, b)) in top.chunks(8).zip(bottom.chunks(8)).enumerate() {
            // Duplicating an edge pixel preserves its weight in the average.
            let a_right = &a[a.len() - 4..];
            let b_right = &b[b.len() - 4..];
            let blue = sum_channel(a, a_right, b, b_right, 0);
            let green = sum_channel(a, a_right, b, b_right, 1);
            let red = sum_channel(a, a_right, b, b_right, 2);
            u[chroma_row + cx] = (((-38 * red - 74 * green + 112 * blue + 512) >> 10) + 128) as u8;
            v[chroma_row + cx] = (((112 * red - 94 * green - 18 * blue + 512) >> 10) + 128) as u8;
        }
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
