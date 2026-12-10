//! Platform keyboard and mouse input injection.

#[cfg(windows)]
mod windows;
#[cfg(windows)]
pub use windows::{MouseButton, key, mouse_button, mouse_move, text, wheel};

// TODO(Linux): add X11 and Wayland injection backends.
