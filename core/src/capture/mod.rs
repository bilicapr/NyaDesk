//! Platform screen capture.

#[cfg(windows)]
mod windows;
#[cfg(windows)]
pub use windows::{CaptureError, DesktopCapture, MonitorInfo, list_monitors};

// TODO(Linux): add X11 and Wayland capture backends.
