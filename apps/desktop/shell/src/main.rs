//! Native desktop shell for NyaDesk.
//!
//! Hosts the Flutter engine through its embedding C API and owns the platform
//! window itself, so the app no longer ships a Flutter `runner/` project
//! (CMake + C++). Windows uses `flutter_windows.dll`; Linux uses
//! `libflutter_linux_gtk.so` with GTK.

#![cfg_attr(all(not(debug_assertions), windows), windows_subsystem = "windows")]

#[cfg(windows)]
mod win;

#[cfg(windows)]
fn main() {
    win::run();
}

#[cfg(not(windows))]
fn main() {
    // The Linux host lives in `linux.rs`; other targets are not built yet.
    #[cfg(target_os = "linux")]
    {
        linux::run();
    }
    #[cfg(not(target_os = "linux"))]
    {
        eprintln!("NyDesk: this platform has no native shell yet.");
        std::process::exit(1);
    }
}

#[cfg(target_os = "linux")]
mod linux;
