//! Video encoders.

#[cfg(windows)]
pub mod ffmpeg_hw;
pub mod h264;
#[cfg(windows)]
pub mod nvenc;
