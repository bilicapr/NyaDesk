//! Video encoders.

#[cfg(windows)]
pub mod ffmpeg_hw;
pub mod h264;
pub mod nal;
#[cfg(windows)]
pub mod nvenc;
