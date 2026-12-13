//! Even-aligned destination geometry shared by capture and input mapping.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Canvas {
    pub w: u32,
    pub h: u32,
    pub x: u32,
    pub y: u32,
    pub cw: u32,
    pub ch: u32,
}

impl Canvas {
    /// Fit the entire source, including upscaling, within a 4:2:0 output.
    pub fn fit(sw: u32, sh: u32, w: u32, h: u32) -> Self {
        let (w, h) = (w.max(2) & !1, h.max(2) & !1);
        let (a, b) = (u64::from(sw.max(1)), u64::from(sh.max(1)));
        let (cw, ch) = if a * u64::from(h) > b * u64::from(w) {
            (w, ((u64::from(w) * b / a) as u32 & !1).max(2))
        } else {
            (((u64::from(h) * a / b) as u32 & !1).max(2), h)
        };
        Self { w, h, x: (w - cw) / 2 & !1, y: (h - ch) / 2 & !1, cw, ch }
    }

    pub fn point(self, x: f64, y: f64) -> Option<(f64, f64)> {
        let map = |v: f64, n: u32, o: u32, c: u32| {
            let p = (v * n as f64).min((n - 1) as f64) - o as f64;
            ((0.0..=1.0).contains(&v) && p >= 0.0 && p < c as f64)
                .then(|| (p / (c - 1) as f64).min(1.0))
        };
        Some((map(x, self.w, self.x, self.cw)?, map(y, self.h, self.y, self.ch)?))
    }

    /// Expand packed planes in place, from the last row up, so each source row
    /// is consumed before the destination can overlap it. NV12 UV is interleaved.
    pub(super) fn pad_plane(self, plane: &mut Vec<u8>, chroma: bool, interleaved: bool) {
        if (self.w, self.h) == (self.cw, self.ch) { return; }
        let sx = if chroma && !interleaved { 2 } else { 1 };
        let sy = if chroma { 2 } else { 1 };
        let black = if chroma { 128 } else { 16 };
        let (stride, height) = ((self.w / sx) as usize, (self.h / sy) as usize);
        let (width, rows) = ((self.cw / sx) as usize, (self.ch / sy) as usize);
        let (left, top) = ((self.x / sx) as usize, (self.y / sy) as usize);
        debug_assert_eq!(plane.len(), width * rows);
        plane.resize(stride * height, black);
        if width == stride {
            plane.copy_within(..width * rows, top * stride);
        } else {
            for row in (0..rows).rev() {
                let src = row * width;
                let dst = (top + row) * stride;
                plane.copy_within(src..src + width, dst + left);
                plane[dst..dst + left].fill(black);
                plane[dst + left + width..dst + stride].fill(black);
            }
        }
        plane[..top * stride].fill(black);
        plane[(top + rows) * stride..].fill(black);
    }
}
