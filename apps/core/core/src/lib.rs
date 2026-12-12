//! NyaDesk core: capture, color conversion, H.264, and input injection.
//!
//! The Rust API is used by `nyadesk-host`. The C ABI is defined in [`ffi`].

pub mod capture;
pub mod convert;
pub mod decode;
pub mod encode;
pub mod ffi;
pub mod frame;
pub mod input;

pub use ffi::nyadesk_core_version;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");
