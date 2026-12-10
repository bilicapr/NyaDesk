use std::time::Duration;

use crate::input;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    HOT_KEY_MODIFIERS, MOD_CONTROL, MOD_SHIFT, VK_F12,
};

pub(super) fn update_input_monitors(monitors: &[nyadesk_core::capture::MonitorInfo]) {
    let rects = monitors
        .iter()
        .map(|m| input::MonitorRect {
            left: m.left,
            top: m.top,
            width: m.width,
            height: m.height,
        })
        .collect();
    input::set_monitors(rects);
}

pub(super) fn lock_workstation() {
    #[link(name = "user32")]
    unsafe extern "system" {
        fn LockWorkStation() -> i32;
    }
    let _ = unsafe { LockWorkStation() };
}

pub(super) fn set_monitor_power(off: bool) {
    use windows::Win32::Foundation::{LPARAM, WPARAM};
    use windows::Win32::UI::WindowsAndMessaging::{
        HWND_BROADCAST, PostMessageW, SC_MONITORPOWER, WM_SYSCOMMAND,
    };
    let state: isize = if off { 2 } else { -1 };
    let _ = unsafe {
        PostMessageW(
            Some(HWND_BROADCAST),
            WM_SYSCOMMAND,
            WPARAM(SC_MONITORPOWER as usize),
            LPARAM(state),
        )
    };
}

const PRIVACY_HOTKEY_ID: i32 = 0x4E44;
const PRIVACY_HOTKEY_MODIFIERS: HOT_KEY_MODIFIERS = HOT_KEY_MODIFIERS(MOD_CONTROL.0 | MOD_SHIFT.0);
const PRIVACY_HOTKEY_VK: u32 = VK_F12.0 as u32;

/// Handle to the Ctrl+Shift+F12 watcher thread; drops (or `stop()`) cleanly.
pub(super) struct PrivacyHotkey {
    thread_id: u32,
    handle: Option<std::thread::JoinHandle<()>>,
}

impl PrivacyHotkey {
    pub(super) fn stop(&mut self) {
        let Some(handle) = self.handle.take() else {
            return;
        };
        use windows::Win32::Foundation::{LPARAM, WPARAM};
        use windows::Win32::UI::WindowsAndMessaging::{PostThreadMessageW, WM_QUIT};
        if self.thread_id != 0 {
            let _ = unsafe { PostThreadMessageW(self.thread_id, WM_QUIT, WPARAM(0), LPARAM(0)) };
        }
        let _ = handle.join();
    }
}

impl Drop for PrivacyHotkey {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Registers a process-wide Ctrl+Shift+F12 hotkey that wakes a monitor turned
/// off by the remote privacy screen. Returns a no-op handle on failure.
pub(super) fn spawn_privacy_hotkey() -> PrivacyHotkey {
    let (ready_tx, ready_rx) = std::sync::mpsc::channel();
    let handle = std::thread::Builder::new()
        .name("privacy-hotkey".into())
        .spawn(move || privacy_hotkey_thread(ready_tx))
        .ok();
    // The thread reports its id first, so `stop()` can always post WM_QUIT.
    let thread_id = ready_rx.recv().unwrap_or(0);
    PrivacyHotkey { thread_id, handle }
}

fn privacy_hotkey_thread(ready: std::sync::mpsc::Sender<u32>) {
    use windows::Win32::System::Threading::GetCurrentThreadId;
    use windows::Win32::UI::Input::KeyboardAndMouse::{RegisterHotKey, UnregisterHotKey};
    use windows::Win32::UI::WindowsAndMessaging::{GetMessageW, MSG, WM_HOTKEY};

    let thread_id = unsafe { GetCurrentThreadId() };
    let _ = ready.send(thread_id);
    // A null HWND registers on this thread, whose message loop below receives
    // WM_HOTKEY. Failure (e.g. the combo is taken) must not affect the daemon.
    if let Err(error) = unsafe {
        RegisterHotKey(
            None,
            PRIVACY_HOTKEY_ID,
            PRIVACY_HOTKEY_MODIFIERS,
            PRIVACY_HOTKEY_VK,
        )
    } {
        tracing::warn!(%error, "failed to register Ctrl+Shift+F12 privacy hotkey");
        return;
    }
    unsafe {
        let mut msg = MSG::default();
        loop {
            let result = GetMessageW(&mut msg, None, 0, 0);
            if result.0 == 0 || result.0 == -1 {
                if result.0 == -1 {
                    tracing::warn!("privacy hotkey message loop failed");
                }
                break;
            }
            if msg.message == WM_HOTKEY && msg.wParam.0 == PRIVACY_HOTKEY_ID as usize {
                tracing::info!("privacy screen disabled via Ctrl+Shift+F12");
                set_monitor_power(false);
            }
        }
        let _ = UnregisterHotKey(None, PRIVACY_HOTKEY_ID);
    }
}

pub(super) const MAX_CLIPBOARD_BYTES: usize = 64 * 1024;

const CF_UNICODETEXT: u32 = 13;

const GMEM_MOVEABLE: u32 = 0x0002;

#[link(name = "user32")]
unsafe extern "system" {
    fn GetClipboardSequenceNumber() -> u32;
    fn OpenClipboard(hWndNewOwner: *mut std::ffi::c_void) -> i32;
    fn CloseClipboard() -> i32;
    fn EmptyClipboard() -> i32;
    fn IsClipboardFormatAvailable(format: u32) -> i32;
    fn GetClipboardData(uFormat: u32) -> *mut std::ffi::c_void;
    fn SetClipboardData(uFormat: u32, hMem: *mut std::ffi::c_void) -> *mut std::ffi::c_void;
}

#[link(name = "kernel32")]
unsafe extern "system" {
    fn GlobalAlloc(uFlags: u32, dwBytes: usize) -> *mut std::ffi::c_void;
    fn GlobalFree(hMem: *mut std::ffi::c_void) -> *mut std::ffi::c_void;
    fn GlobalLock(hMem: *mut std::ffi::c_void) -> *mut std::ffi::c_void;
    fn GlobalUnlock(hMem: *mut std::ffi::c_void) -> i32;
    fn GlobalSize(hMem: *mut std::ffi::c_void) -> usize;
}

struct ClipboardGuard;

impl Drop for ClipboardGuard {
    fn drop(&mut self) {
        let _ = unsafe { CloseClipboard() };
    }
}

struct GlobalLockGuard(*mut std::ffi::c_void);

impl Drop for GlobalLockGuard {
    fn drop(&mut self) {
        let _ = unsafe { GlobalUnlock(self.0) };
    }
}

pub(super) fn clipboard_sequence_number() -> u32 {
    unsafe { GetClipboardSequenceNumber() }
}

fn decode_clipboard_utf16(slice: &[u16], more_units_in_handle: bool) -> Option<String> {
    let units = match slice.iter().position(|&c| c == 0) {
        Some(pos) => &slice[..pos],
        None if more_units_in_handle => return None,
        None => slice,
    };
    if units.is_empty() {
        return None;
    }
    let text = String::from_utf16_lossy(units);
    if text.is_empty() || text.len() > MAX_CLIPBOARD_BYTES {
        return None;
    }
    Some(text)
}

/// Reads `CF_UNICODETEXT` from the Windows clipboard (capped at 64 KiB UTF-8).
/// Returns `Err(())` only if `OpenClipboard` failed transiently because another
/// application currently holds the clipboard lock.
pub(super) fn read_clipboard_text() -> std::result::Result<Option<String>, ()> {
    unsafe {
        if IsClipboardFormatAvailable(CF_UNICODETEXT) == 0 {
            return Ok(None);
        }
        if OpenClipboard(std::ptr::null_mut()) == 0 {
            return Err(());
        }
        let _guard = ClipboardGuard;
        let handle = GetClipboardData(CF_UNICODETEXT);
        if handle.is_null() {
            return Ok(None);
        }
        let byte_len = GlobalSize(handle);
        if byte_len < 2 {
            return Ok(None);
        }
        let ptr = GlobalLock(handle) as *const u16;
        if ptr.is_null() {
            return Ok(None);
        }
        let _lock = GlobalLockGuard(handle);
        let total_units = byte_len / 2;
        let max_scan = MAX_CLIPBOARD_BYTES + 1;
        let scan_len = total_units.min(max_scan);
        let slice = std::slice::from_raw_parts(ptr, scan_len);
        Ok(decode_clipboard_utf16(slice, total_units > scan_len))
    }
}

pub(super) fn set_clipboard_text(text: &str) -> bool {
    if text.is_empty() || text.len() > MAX_CLIPBOARD_BYTES {
        return false;
    }
    let utf16: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
    let Some(byte_len) = utf16.len().checked_mul(std::mem::size_of::<u16>()) else {
        return false;
    };
    unsafe {
        let mut opened = false;
        for attempt in 0..3 {
            if OpenClipboard(std::ptr::null_mut()) != 0 {
                opened = true;
                break;
            }
            if attempt < 2 {
                std::thread::sleep(Duration::from_millis(2));
            }
        }
        if !opened {
            return false;
        }
        let _guard = ClipboardGuard;
        if EmptyClipboard() == 0 {
            return false;
        }
        let hmem = GlobalAlloc(GMEM_MOVEABLE, byte_len);
        if hmem.is_null() {
            return false;
        }
        let dst = GlobalLock(hmem) as *mut u16;
        if dst.is_null() {
            let _ = GlobalFree(hmem);
            return false;
        }
        std::ptr::copy_nonoverlapping(utf16.as_ptr(), dst, utf16.len());
        let _ = GlobalUnlock(hmem);
        if SetClipboardData(CF_UNICODETEXT, hmem).is_null() {
            let _ = GlobalFree(hmem);
            return false;
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::{
        MAX_CLIPBOARD_BYTES, PRIVACY_HOTKEY_ID, PRIVACY_HOTKEY_MODIFIERS, PRIVACY_HOTKEY_VK,
        decode_clipboard_utf16,
    };
    use windows::Win32::UI::Input::KeyboardAndMouse::{MOD_CONTROL, MOD_SHIFT, VK_F12};

    #[test]
    fn privacy_hotkey_constants_match_ctrl_shift_f12() {
        assert_eq!(PRIVACY_HOTKEY_MODIFIERS.0, MOD_CONTROL.0 | MOD_SHIFT.0);
        assert_eq!(PRIVACY_HOTKEY_VK, VK_F12.0 as u32);
        assert_ne!(PRIVACY_HOTKEY_ID, 0);
    }

    #[test]
    fn clipboard_utf16_decode_and_size_cap() {
        let sample = "NyaDesk 剪贴板测试 123";
        let mut units: Vec<u16> = sample.encode_utf16().chain(std::iter::once(0)).collect();
        units.extend_from_slice(&[0x41, 0x42]); // trailing garbage after NUL
        assert_eq!(
            decode_clipboard_utf16(&units, false).as_deref(),
            Some(sample)
        );
        assert_eq!(decode_clipboard_utf16(&[0], false), None);
        assert_eq!(decode_clipboard_utf16(&[], false), None);

        // Truncated scan without NUL (indicates >64 KiB text) must be rejected.
        let exact_cap: Vec<u16> = vec![b'a' as u16; MAX_CLIPBOARD_BYTES];
        assert_eq!(
            decode_clipboard_utf16(&exact_cap, false).map(|s| s.len()),
            Some(MAX_CLIPBOARD_BYTES)
        );
        assert_eq!(decode_clipboard_utf16(&exact_cap, true), None);

        let over_cap: Vec<u16> = vec![b'a' as u16; MAX_CLIPBOARD_BYTES + 1];
        assert_eq!(decode_clipboard_utf16(&over_cap, false), None);
    }
}
