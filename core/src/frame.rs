//! Owned, top-down video frames. Strides are in bytes.

#[derive(Debug)]
pub struct Frame {
    pub width: u32,
    pub height: u32,
    /// Index of the captured screen. The primary screen is 0.
    pub screen: u8,
    /// Capture time in microseconds relative to the capture instance's start.
    pub pts_us: u64,
    pub seq: u64,
    pub data: FrameData,
}

#[derive(Debug)]
pub enum FrameData {
    Bgra {
        stride: usize,
        pixels: Vec<u8>,
    },
    /// Y, U, V planes. Chroma dimensions are rounded up for odd frame sizes.
    I420 {
        strides: [usize; 3],
        planes: [Vec<u8>; 3],
    },
}
