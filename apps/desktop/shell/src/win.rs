//! Windows host: a hand-written Win32 window that owns a Flutter view.
//!
//! Everything here goes through `windows-sys`, which is nothing but `extern`
//! declarations — no proc-macro crates, so the shell links on a bare toolchain.

use std::ffi::c_void;
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicIsize, AtomicU64, AtomicUsize, Ordering};

use windows_sys::Win32::Foundation::{
    CloseHandle, GetLastError, ERROR_ALREADY_EXISTS, FALSE, HANDLE, HWND, LPARAM, LRESULT, POINT,
    RECT, TRUE, WPARAM,
};
use windows_sys::Win32::Graphics::Dwm::{
    DwmSetWindowAttribute, DWMWA_BORDER_COLOR, DWMWA_COLOR_NONE, DWMWA_USE_IMMERSIVE_DARK_MODE,
};
use windows_sys::Win32::Graphics::Gdi::{
    GetMonitorInfoW, MonitorFromPoint, MonitorFromWindow, MONITORINFO, MONITOR_DEFAULTTONEAREST,
};
use windows_sys::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED};
use windows_sys::Win32::System::LibraryLoader::{GetModuleHandleW, GetProcAddress, LoadLibraryW};
use windows_sys::Win32::System::Registry::{
    RegGetValueW, HKEY, HKEY_CURRENT_USER, RRF_RT_REG_DWORD,
};
use windows_sys::Win32::System::Threading::CreateMutexW;
use windows_sys::Win32::UI::HiDpi::{
    SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::SetFocus;
use windows_sys::Win32::Globalization::GetUserDefaultUILanguage;
use windows_sys::Win32::UI::Shell::{
    Shell_NotifyIconW, NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY,
    NOTIFYICONDATAW,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyIcon, DestroyMenu,
    DestroyWindow, DispatchMessageW, FindWindowW, GetClientRect, GetCursorPos, GetMessageW,
    GetSystemMetrics, GetWindowLongPtrW, GetWindowRect, IsIconic, LoadCursorW, LoadImageW,
    MoveWindow, PostMessageW, PostQuitMessage, RegisterClassW, RegisterWindowMessageW,
    SetForegroundWindow, SetParent, SetWindowLongPtrW, SetWindowPos, ShowWindow, TrackPopupMenu,
    TranslateMessage, CREATESTRUCTW,
    CS_HREDRAW, CS_VREDRAW, CW_USEDEFAULT, GWLP_USERDATA, GWL_STYLE, IDC_ARROW, IMAGE_ICON,
    LR_DEFAULTCOLOR, MF_SEPARATOR, MF_STRING, MINMAXINFO, MSG, SM_CXSMICON, SM_CYSMICON,
    SWP_NOACTIVATE, SWP_NOZORDER, SW_HIDE, SW_RESTORE, SW_SHOWNORMAL, TPM_BOTTOMALIGN, TPM_RETURNCMD,
    TPM_RIGHTBUTTON, WINDOW_EX_STYLE, WM_ACTIVATE, WM_CLOSE, WM_DESTROY, WM_DPICHANGED,
    WM_DWMCOLORIZATIONCOLORCHANGED, WM_FONTCHANGE, WM_GETMINMAXINFO, WM_LBUTTONDBLCLK,
    WM_LBUTTONUP, WM_NCACTIVATE, WM_NCCALCSIZE, WM_NCCREATE, WM_NCDESTROY, WM_RBUTTONUP, WM_SIZE,
    WNDCLASSW,
    WS_CLIPCHILDREN, WS_MAXIMIZEBOX, WS_MINIMIZEBOX, WS_POPUP, WS_SYSMENU, WS_THICKFRAME,
    WS_VISIBLE,
};

type EngineRef = *mut c_void;
type ViewControllerRef = *mut c_void;
type ViewRef = *mut c_void;

#[repr(C)]
struct EngineProperties {
    assets_path: *const u16,
    icu_data_path: *const u16,
    aot_library_path: *const u16,
    dart_entrypoint: *const i8,
    dart_entrypoint_argc: i32,
    dart_entrypoint_argv: *const *const i8,
    gpu_preference: i32,
    ui_thread_policy: i32,
    accessibility_mode: i32,
}

type EngineCreateFn = unsafe extern "C" fn(*const EngineProperties) -> EngineRef;
type ControllerCreateFn = unsafe extern "C" fn(i32, i32, EngineRef) -> ViewControllerRef;
type ControllerDestroyFn = unsafe extern "C" fn(ViewControllerRef);
type ControllerEngineFn = unsafe extern "C" fn(ViewControllerRef) -> EngineRef;
type ControllerViewFn = unsafe extern "C" fn(ViewControllerRef) -> ViewRef;
type ControllerRedrawFn = unsafe extern "C" fn(ViewControllerRef);
type ControllerProcFn =
    unsafe extern "C" fn(ViewControllerRef, HWND, u32, WPARAM, LPARAM, *mut LRESULT) -> bool;
type ViewHwndFn = unsafe extern "C" fn(ViewRef) -> HWND;
type ReloadFontsFn = unsafe extern "C" fn(EngineRef);
type NextFrameFn =
    unsafe extern "C" fn(EngineRef, Option<unsafe extern "C" fn(*mut c_void)>, *mut c_void);
type DpiForMonitorFn = unsafe extern "C" fn(*mut c_void) -> u32;

/// Function table resolved from `flutter_windows.dll` at startup.
struct Api {
    engine_create: EngineCreateFn,
    controller_create: ControllerCreateFn,
    controller_destroy: ControllerDestroyFn,
    controller_engine: ControllerEngineFn,
    controller_view: ControllerViewFn,
    controller_redraw: ControllerRedrawFn,
    controller_proc: ControllerProcFn,
    view_hwnd: ViewHwndFn,
    reload_fonts: ReloadFontsFn,
    next_frame: NextFrameFn,
    dpi_for_monitor: DpiForMonitorFn,
}

fn symbol<T: Copy>(module: *mut c_void, name: &'static [u8]) -> Option<T> {
    unsafe {
        let raw = GetProcAddress(module as _, name.as_ptr())?;
        Some(std::mem::transmute_copy(&raw))
    }
}

impl Api {
    fn load() -> Option<Api> {
        unsafe {
            let module = LoadLibraryW(wide("flutter_windows.dll").as_ptr());
            if module.is_null() {
                return None;
            }
            Some(Api {
                engine_create: symbol(module, b"FlutterDesktopEngineCreate\0")?,
                controller_create: symbol(module, b"FlutterDesktopViewControllerCreate\0")?,
                controller_destroy: symbol(module, b"FlutterDesktopViewControllerDestroy\0")?,
                controller_engine: symbol(module, b"FlutterDesktopViewControllerGetEngine\0")?,
                controller_view: symbol(module, b"FlutterDesktopViewControllerGetView\0")?,
                controller_redraw: symbol(module, b"FlutterDesktopViewControllerForceRedraw\0")?,
                controller_proc: symbol(
                    module,
                    b"FlutterDesktopViewControllerHandleTopLevelWindowProc\0",
                )?,
                view_hwnd: symbol(module, b"FlutterDesktopViewGetHWND\0")?,
                reload_fonts: symbol(module, b"FlutterDesktopEngineReloadSystemFonts\0")?,
                next_frame: symbol(module, b"FlutterDesktopEngineSetNextFrameCallback\0")?,
                dpi_for_monitor: symbol(module, b"FlutterDesktopGetDpiForMonitor\0")?,
            })
        }
    }
}

struct Shell {
    api: Api,
    controller: ViewControllerRef,
    engine: EngineRef,
    child: HWND,
    /// Only the main window ends the process when it closes. A session window is
    /// opened and closed repeatedly while the app keeps running.
    is_main: bool,
}

fn wide(value: &str) -> Vec<u16> {
    value.encode_utf16().chain(std::iter::once(0)).collect()
}

/// Append one line to the shell trace file.
///
/// Off unless `NYADESK_SHELL_TRACE` is set: startup is the only place that
/// calls this, but a shipped shell should not leave files in `%TEMP%` or pay a
/// file open per call.
fn trace(message: &str) {
    static ENABLED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    if !*ENABLED.get_or_init(|| std::env::var_os("NYADESK_SHELL_TRACE").is_some()) {
        return;
    }
    use std::io::Write;
    let path = std::env::temp_dir().join("nyadesk-shell.log");
    if let Ok(mut file) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
    {
        let _ = writeln!(file, "[{:?}] {message}", std::time::SystemTime::now());
    }
}

fn scale(value: i32, factor: f64) -> i32 {
    (value as f64 * factor).round() as i32
}

unsafe extern "C" fn on_first_frame(user_data: *mut c_void) {
    unsafe {
        let hwnd = user_data as HWND;
        let rect = client_rect(hwnd);
        trace(&format!(
            "first frame callback hwnd={hwnd:p} visible={} client={}x{}",
            GetWindowLongPtrW(hwnd, GWL_STYLE) & WS_VISIBLE as isize != 0,
            rect.right - rect.left,
            rect.bottom - rect.top
        ));
        ShowWindow(hwnd, SW_SHOWNORMAL);

        // The engine scans the asset bundle for faces once, when the view first
        // builds its render surface. If that scan happens before the bundle is
        // reachable, MaterialIcons is silently dropped and only .notdef boxes
        // survive -- text keeps working because every glyph falls back to a
        // system face. Asking for a rescan once the window is live is cheap and
        // makes the shell robust against that ordering.
        let shell = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut Shell;
        if !shell.is_null() {
            let reload = (*shell).api.reload_fonts;
            reload((*shell).engine);
            trace("first frame: requested a font rescan");
        }
    }
}

unsafe fn update_theme(hwnd: HWND) {
    unsafe {
        let mut light_mode: u32 = 1;
        let mut size = std::mem::size_of::<u32>() as u32;
        let status = RegGetValueW(
            HKEY_CURRENT_USER,
            wide("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize").as_ptr(),
            wide("AppsUseLightTheme").as_ptr(),
            RRF_RT_REG_DWORD,
            null_mut(),
            &mut light_mode as *mut u32 as *mut c_void,
            &mut size,
        );
        if status == 0 {
            let dark: i32 = if light_mode == 0 { TRUE } else { FALSE };
            DwmSetWindowAttribute(
                hwnd,
                DWMWA_USE_IMMERSIVE_DARK_MODE as u32,
                &dark as *const i32 as *const c_void,
                std::mem::size_of::<i32>() as u32,
            );
        }
        suppress_accent_border(hwnd);
    }
}

/// Turns off the Windows 11 accent border around the window.
///
/// The system re-evaluates the border when activation changes, so a
/// DWMWA_BORDER_COLOR of NONE that was set once at creation does not stick:
/// every focus change paints a pale ring around the window for a frame. Call
/// this again from the activation handler, not only from [update_theme].
unsafe fn suppress_accent_border(hwnd: HWND) {
    unsafe {
        // Windows 11 paints a one-pixel accent border around the active window
        // and keeps a dimmer one while it is inactive. The column and the pages
        // already end at the window edge, so that border reads as a white line
        // that appears and disappears with focus; DWMWA_COLOR_NONE turns it off
        // for both states. Windows 10 ignores the attribute.
        let no_border: u32 = DWMWA_COLOR_NONE;
        DwmSetWindowAttribute(
            hwnd,
            DWMWA_BORDER_COLOR as u32,
            &no_border as *const u32 as *const c_void,
            std::mem::size_of::<u32>() as u32,
        );
    }
}

unsafe fn client_rect(hwnd: HWND) -> RECT {
    unsafe {
        let mut rect = RECT::default();
        GetClientRect(hwnd, &mut rect);
        rect
    }
}

unsafe fn window_rect(hwnd: HWND) -> RECT {
    unsafe {
        let mut rect = RECT::default();
        GetWindowRect(hwnd, &mut rect);
        rect
    }
}

unsafe fn fill_child(hwnd: HWND, child: HWND) {
    unsafe {
        if child.is_null() {
            return;
        }
        let rect = client_rect(hwnd);
        MoveWindow(child, 0, 0, rect.right - rect.left, rect.bottom - rect.top, TRUE);
    }
}

// Window-message tracing that survives a hang.
//
// The shell froze with no crash and no error: the frame counter stopped and the
// title bar read "not responding". A trace that only writes a line per message
// cannot help once the thread that writes it is the one stuck, so the ring is
// written by a watchdog thread instead: it keeps the recent enter/exit pairs in
// memory and dumps them when the message loop has been silent for seconds. The
// last unpaired `enter` names the message whose handler never returned.
const EVENT_SLOTS: usize = 512;

static EVENT_RING: [AtomicU64; EVENT_SLOTS] = [const { AtomicU64::new(0) }; EVENT_SLOTS];
static EVENT_POS: AtomicUsize = AtomicUsize::new(0);
static HEARTBEAT_MS: AtomicU64 = AtomicU64::new(0);

fn epoch_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis() as u64)
        .unwrap_or(0)
}

fn note_message(message: u32, entering: bool) {
    let stamp = epoch_ms();
    HEARTBEAT_MS.store(stamp, Ordering::Relaxed);
    // Low 31 bits carry the timestamp (good for ~24 days of uptime), bit 31 is
    // the enter/exit flag, the high half is the message id.
    let flag = if entering { 1u64 << 31 } else { 0 };
    let value = ((message as u64) << 32) | flag | (stamp & 0x7fff_ffff);
    let slot = EVENT_POS.fetch_add(1, Ordering::Relaxed) % EVENT_SLOTS;
    EVENT_RING[slot].store(value, Ordering::Relaxed);
}

fn spawn_stall_watchdog() {
    std::thread::Builder::new()
        .name("nyadesk-stall-watchdog".to_owned())
        .spawn(|| {
            let mut last_dump = 0u64;
            loop {
                std::thread::sleep(std::time::Duration::from_millis(500));
                let beat = HEARTBEAT_MS.load(Ordering::Relaxed);
                if beat == 0 {
                    continue;
                }
                let now = epoch_ms();
                let quiet = now.saturating_sub(beat);
                if quiet < 3000 || now.saturating_sub(last_dump) < 3000 {
                    continue;
                }
                last_dump = now;
                let position = EVENT_POS.load(Ordering::Relaxed);
                let first = position.saturating_sub(EVENT_SLOTS);
                let mut report = format!("=== message loop silent for {quiet} ms ===\n");
                for seq in first..position {
                    let value = EVENT_RING[seq % EVENT_SLOTS].load(Ordering::Relaxed);
                    let idle = (value >> 32) as u32;
                    let flag = if value & (1u64 << 31) != 0 { "enter" } else { "exit " };
                    report.push_str(&format!("  seq={seq} {flag} msg=0x{idle:04x}\n"));
                }
                trace(&report);
            }
        })
        .expect("stall watchdog thread");
}

/// Records that a message handler started, and that it returned, so a hang names
/// the handler that never finished.
struct MessageGuard(u32);

impl Drop for MessageGuard {
    fn drop(&mut self) {
        note_message(self.0, false);
    }
}

impl MessageGuard {
    fn new(message: u32) -> Self {
        note_message(message, true);
        Self(message)
    }
}

unsafe extern "system" fn wnd_proc(hwnd: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    unsafe {
        let _guard = MessageGuard::new(message);

        if message == WM_NCCREATE {
            let create = lparam as *const CREATESTRUCTW;
            if !create.is_null() {
                let shell = (*create).lpCreateParams as *mut Shell;
                SetWindowLongPtrW(hwnd, GWLP_USERDATA, shell as isize);
            }
            return DefWindowProcW(hwnd, message, wparam, lparam);
        }

        let raw = GetWindowLongPtrW(hwnd, GWLP_USERDATA) as *mut Shell;
        if !raw.is_null() {
            let shell = &mut *raw;

            if !shell.controller.is_null() {
                let mut result: LRESULT = 0;
                if (shell.api.controller_proc)(
                    shell.controller,
                    hwnd,
                    message,
                    wparam,
                    lparam,
                    &mut result,
                ) {
                    return result;
                }
            }

            match message {
                WM_APP_TRAY => {
                    // The low word of lParam is the mouse message Explorer is
                    // relaying; the tray icon itself never gets a window.
                    let event = (lparam as u32) & 0xffff;
                    match event {
                        WM_LBUTTONUP | WM_LBUTTONDBLCLK => show_main_window(hwnd),
                        WM_RBUTTONUP => popup_tray_menu(hwnd),
                        _ => {}
                    }
                    return 0;
                }
                WM_APP_QUIT => {
                    remove_tray_icon(hwnd);
                    // A real close, so the Dart hook releases the daemon pipe.
                    PostMessageW(hwnd, WM_CLOSE, 1, 0);
                    return 0;
                }
                WM_APP_HIDE => {
                    // Posted by Dart when the close button means "keep running in
                    // the tray". WM_CLOSE is not used for that: the Dart hook on
                    // it releases the daemon pipe, which would drop the control
                    // connection on a mere hide.
                    if shell.is_main {
                        hide_to_tray(hwnd);
                    }
                    return 0;
                }
                message if message == taskbar_created() => {
                    // Explorer restarted and dropped every tray icon with it.
                    add_tray_icon(hwnd);
                    return 0;
                }
                WM_DESTROY => {
                    // Only the control panel ends the process. A session window is
                    // opened and closed while the app keeps running, so closing it
                    // must not post the quit message.
                    if shell.is_main {
                        remove_tray_icon(hwnd);
                        PostQuitMessage(0);
                    }
                    return 0;
                }
                WM_NCDESTROY => {
                    // The session window owns its engine through its view
                    // controller, so tearing the controller down here is what
                    // frees the Dart isolate. The main window keeps its own
                    // lifetime and is destroyed by `run`.
                    if !shell.is_main {
                        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
                        let owned = Box::from_raw(raw);
                        if !owned.controller.is_null() {
                            (owned.api.controller_destroy)(owned.controller);
                        }
                    }
                    return DefWindowProcW(hwnd, message, wparam, lparam);
                }
                WM_APP_OPEN_SESSION => {
                    let spec = SESSION_REQUEST.lock().ok().and_then(|mut queue| queue.pop());
                    if let Some(spec) = spec {
                        create_session_window(&spec);
                    }
                    return 0;
                }
                WM_NCCALCSIZE => {
                    // Flutter draws the frame, Windows does not: collapsing the
                    // non-client area lets the view cover the window edge to edge.
                    // WS_THICKFRAME stays on, so the DWM shadow and the resize
                    // border survive even though no title bar is drawn.
                    if wparam != 0 {
                        return 0;
                    }
                    return DefWindowProcW(hwnd, message, wparam, lparam);
                }
                WM_GETMINMAXINFO => {
                    // A popup-style window maximises over the taskbar unless the
                    // maximised rectangle is pinned to the work area.
                    let info = lparam as *mut MINMAXINFO;
                    if !info.is_null() {
                        let monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
                        let mut monitor_info = MONITORINFO {
                            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
                            ..Default::default()
                        };
                        if GetMonitorInfoW(monitor, &mut monitor_info) != 0 {
                            let work = monitor_info.rcWork;
                            let full = monitor_info.rcMonitor;
                            (*info).ptMaxPosition.x = work.left - full.left;
                            (*info).ptMaxPosition.y = work.top - full.top;
                            (*info).ptMaxSize.x = work.right - work.left;
                            (*info).ptMaxSize.y = work.bottom - work.top;
                        }
                        return 0;
                    }
                    return DefWindowProcW(hwnd, message, wparam, lparam);
                }                WM_DPICHANGED => {
                    let suggested = lparam as *const RECT;
                    if !suggested.is_null() {
                        let rect = *suggested;
                        SetWindowPos(
                            hwnd,
                            null_mut(),
                            rect.left,
                            rect.top,
                            rect.right - rect.left,
                            rect.bottom - rect.top,
                            SWP_NOZORDER | SWP_NOACTIVATE,
                        );
                    }
                    return 0;
                }
                WM_SIZE => {
                    fill_child(hwnd, shell.child);
                    return 0;
                }
                WM_NCACTIVATE => {
                    // This window draws its whole frame in Flutter: there is no
                    // system non-client area to repaint on activation. Letting
                    // DefWindowProc handle the message paints the standard
                    // frame for one frame before the custom content returns.
                    suppress_accent_border(hwnd);
                    return 1;
                }
                WM_ACTIVATE => {
                    // DWM paints the accent border again on every activation
                    // change; suppress it before the next frame is composed.
                    suppress_accent_border(hwnd);
                    if !shell.child.is_null() {
                        SetFocus(shell.child);
                    }
                    return 0;
                }
                WM_DWMCOLORIZATIONCOLORCHANGED => {
                    update_theme(hwnd);
                    return 0;
                }
                WM_FONTCHANGE => {
                    if !shell.engine.is_null() {
                        (shell.api.reload_fonts)(shell.engine);
                    }
                }
                _ => {}
            }
        }

        DefWindowProcW(hwnd, message, wparam, lparam)
    }
}

/// Requests from Dart land here; the UI thread drains the queue.
static SESSION_REQUEST: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());
static MAIN_HWND: AtomicIsize = AtomicIsize::new(0);
const WM_APP_OPEN_SESSION: u32 = 0x0400 + 1;

// WM_NULL, spelled out because windows-sys exports it only under a longer name.
const WM_NULL_MESSAGE: u32 = 0;

// --- System tray -----------------------------------------------------------
//
// The window is a borderless popup with no taskbar presence once it is hidden,
// so the tray icon is the only way back. It is owned by this shell rather than
// by Dart: the icon has to survive while the Flutter engine is busy, and a
// Dart-side Shell_NotifyIconW call would die with the isolate.
//
// The close button and the minimise button both route through
// nyadesk_hide_to_tray, which hides the window here. Dart then decides whether
// that was a hide or a quit: only a quit releases the daemon pipe and posts
// WM_CLOSE.

const TRAY_UID: u32 = 1;
const WM_APP_TRAY: u32 = 0x0400 + 2;
const WM_APP_QUIT: u32 = 0x0400 + 4;
const WM_APP_HIDE: u32 = 0x0400 + 5;

static TRAY_ICON: AtomicIsize = AtomicIsize::new(0);
static TRAY_REGISTERED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// The id Explorer broadcasts after it restarts, or 0 if it cannot be asked.
///
/// A restarted taskbar keeps none of the icons registered with the old one, so
/// the shell listens for this message and adds its icon again.
fn taskbar_created() -> u32 {
    static ID: std::sync::OnceLock<u32> = std::sync::OnceLock::new();
    *ID.get_or_init(|| unsafe { RegisterWindowMessageW(wide("TaskbarCreated").as_ptr()) })
}

fn ui_is_chinese() -> bool {
    // The low ten bits of a Windows language id are the primary language; 0x04
    // is Chinese in every script variant.
    unsafe { GetUserDefaultUILanguage() & 0x3ff == 0x04 }
}

fn tray_tooltip() -> Vec<u16> {
    let text = if ui_is_chinese() {
        "NyaDesk - 远程桌面"
    } else {
        "NyaDesk - remote desktop"
    };
    wide(text)
}

/// Loads the icon this executable carries as resource id 1 (written by build.rs).
unsafe fn load_tray_icon() -> isize {
    unsafe {
        let cached = TRAY_ICON.load(Ordering::Acquire);
        if cached != 0 {
            return cached;
        }
        let instance = GetModuleHandleW(null()) as *mut c_void;
        let width = GetSystemMetrics(SM_CXSMICON);
        let height = GetSystemMetrics(SM_CYSMICON);
        // MAKEINTRESOURCE(1): the low word is the id, the high word is zero.
        let resource = 1usize as *const u16;
        let icon = LoadImageW(instance, resource, IMAGE_ICON, width, height, LR_DEFAULTCOLOR);
        let icon = icon as isize;
        if icon != 0 {
            TRAY_ICON.store(icon, Ordering::Release);
        }
        icon
    }
}

fn tray_data(hwnd: HWND, icon: isize) -> NOTIFYICONDATAW {
    let mut data = NOTIFYICONDATAW::default();
    data.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
    data.hWnd = hwnd;
    data.uID = TRAY_UID;
    data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
    data.uCallbackMessage = WM_APP_TRAY;
    data.hIcon = icon as *mut c_void;
    let tooltip = tray_tooltip();
    let count = tooltip.len().min(data.szTip.len());
    data.szTip[..count].copy_from_slice(&tooltip[..count]);
    data
}

/// Adds the icon, or refreshes it when Explorer has restarted.
unsafe fn add_tray_icon(hwnd: HWND) {
    unsafe {
        if hwnd.is_null() {
            return;
        }
        let icon = load_tray_icon();
        if icon == 0 {
            // A missing resource is worth a log line: without an icon the tray
            // shows a blank square that reads as a rendering bug.
            trace("tray: the icon resource could not be loaded");
        }
        let data = tray_data(hwnd, icon);
        if Shell_NotifyIconW(NIM_ADD, &data) == 0 {
            // A stale icon left by a previous run answers NIM_ADD with FALSE; the
            // modify call re-points that entry at this window instead.
            Shell_NotifyIconW(NIM_MODIFY, &data);
        }
        TRAY_REGISTERED.store(true, Ordering::Release);
        trace("tray: icon registered");
    }
}

unsafe fn remove_tray_icon(hwnd: HWND) {
    unsafe {
        if !TRAY_REGISTERED.swap(false, Ordering::AcqRel) {
            return;
        }
        let data = tray_data(hwnd, 0);
        Shell_NotifyIconW(NIM_DELETE, &data);
        // The icon handle came from LoadImageW and is not owned by Explorer, so
        // it leaks once per run unless it is destroyed here.
        let icon = TRAY_ICON.swap(0, Ordering::AcqRel);
        if icon != 0 {
            DestroyIcon(icon as *mut c_void);
        }
        trace("tray: icon removed");
    }
}

unsafe fn show_main_window(hwnd: HWND) {
    unsafe {
        if hwnd.is_null() {
            return;
        }
        // A hidden window keeps its placement, but a minimised one has to be
        // restored before ShowWindow makes it visible again.
        if IsIconic(hwnd) != 0 {
            ShowWindow(hwnd, SW_SHOWNORMAL);
        }
        ShowWindow(hwnd, SW_SHOWNORMAL);
        SetForegroundWindow(hwnd);
    }
}

unsafe fn popup_tray_menu(hwnd: HWND) {
    unsafe {
        let menu = CreatePopupMenu();
        if menu.is_null() {
            return;
        }
        let (open, quit) = if ui_is_chinese() {
            ("显示主窗口", "退出")
        } else {
            ("Show main window", "Quit")
        };
        let open = wide(open);
        let quit = wide(quit);
        AppendMenuW(menu, MF_STRING, 1, open.as_ptr());
        AppendMenuW(menu, MF_SEPARATOR, 0, null());
        AppendMenuW(menu, MF_STRING, 2, quit.as_ptr());

        let mut point = POINT::default();
        GetCursorPos(&mut point);
        // Without SetForegroundWindow the menu does not take focus and stays on
        // screen after the user clicks elsewhere -- the classic tray-menu bug.
        SetForegroundWindow(hwnd);
        let command = TrackPopupMenu(
            menu,
            TPM_RIGHTBUTTON | TPM_BOTTOMALIGN | TPM_RETURNCMD,
            point.x,
            point.y,
            0,
            hwnd,
            null(),
        );
        // The documented workaround for a menu that refuses to dismiss.
        PostMessageW(hwnd, WM_NULL_MESSAGE, 0, 0);
        DestroyMenu(menu);

        match command {
            1 => show_main_window(hwnd),
            2 => {
                remove_tray_icon(hwnd);
                // A non-zero wParam tells the Dart close hook that this is a real
                // quit rather than a click on the close button, which the user
                // configured to hide the window instead.
                PostMessageW(hwnd, WM_CLOSE, 1, 0);
            }
            _ => {}
        }
    }
}

/// Hides the main window into the tray.
///
/// Called from Dart through the close and minimise buttons. WM_CLOSE is
/// deliberately not used: the Dart-side hook on that message releases the
/// daemon pipe, which would close the control connection on a mere hide.
unsafe fn hide_to_tray(hwnd: HWND) {
    unsafe {
        if hwnd.is_null() {
            return;
        }
        add_tray_icon(hwnd);
        ShowWindow(hwnd, SW_HIDE);
        trace("tray: main window hidden");
    }
}



/// Opens a second top-level window with its own engine and its own Dart isolate.
///
/// The main window is a control panel; a remote session is a window of its own,
/// the way Sunlogin and ToDesk present one. Dart cannot create a Flutter engine,
/// and a window made on the Dart thread would own the wrong message queue, so
/// Dart hands the spec to this function and the UI thread creates it.
///
/// `spec` is `title ␟ width ␟ height ␟ argv…` in UTF-8.
#[unsafe(no_mangle)]
pub extern "C" fn nyadesk_open_session_window(utf8: *const u8, len: usize) -> i32 {
    unsafe {
        if utf8.is_null() || len == 0 {
            return 0;
        }
        let Ok(spec) = std::str::from_utf8(std::slice::from_raw_parts(utf8, len)) else {
            return 0;
        };
        let Ok(mut queue) = SESSION_REQUEST.lock() else {
            return 0;
        };
        queue.push(spec.to_owned());
        drop(queue);
        let hwnd = MAIN_HWND.load(Ordering::Acquire) as HWND;
        if hwnd.is_null() {
            return 0;
        }
        if PostMessageW(hwnd, WM_APP_OPEN_SESSION, 0, 0) != 0 {
            1
        } else {
            0
        }
    }
}

/// Builds the session window: engine first (Dart entry point `sessionMain`),
/// then the frame, then the view controller, then parenting the view into it.
unsafe fn create_session_window(spec: &str) -> Option<HWND> {
    unsafe {
        let mut parts = spec.split('\u{1f}');
        let title = parts.next().filter(|value| !value.is_empty()).unwrap_or("NyaDesk");
        let width: i32 = parts.next().and_then(|value| value.parse().ok()).unwrap_or(1280);
        let height: i32 = parts.next().and_then(|value| value.parse().ok()).unwrap_or(800);
        let arguments: Vec<std::ffi::CString> =
            parts.filter_map(|arg| std::ffi::CString::new(arg).ok()).collect();
        let argument_refs: Vec<*const i8> = arguments.iter().map(|arg| arg.as_ptr()).collect();

        let api = Api::load()?;
        let install_root = std::env::current_exe()
            .ok()
            .and_then(|exe| exe.parent().map(|dir| dir.to_path_buf()))
            .map(|dir| dir.to_string_lossy().to_string())
            .unwrap_or_else(|| ".".to_string());
        let assets = wide(&format!("{install_root}\\data\\flutter_assets"));
        let icu = wide(&format!("{install_root}\\data\\icudtl.dat"));
        let aot = wide(&format!("{install_root}\\data\\app.so"));
        // `dart_entrypoint` is a UTF-8 C string, not a wide one.
        let entrypoint = std::ffi::CString::new("sessionMain").ok()?;

        let properties = EngineProperties {
            assets_path: assets.as_ptr(),
            icu_data_path: icu.as_ptr(),
            aot_library_path: aot.as_ptr(),
            dart_entrypoint: entrypoint.as_ptr(),
            dart_entrypoint_argc: argument_refs.len() as i32,
            dart_entrypoint_argv: argument_refs.as_ptr(),
            gpu_preference: 0,
            // 1 = FlutterDesktopEngineUiThreadPolicy::kRunOnPlatformThread
            // (0 = Default, 2 = RunOnSeparateThread in the embedding header).
            ui_thread_policy: 1,
            accessibility_mode: if std::env::var_os("NYADESK_SHELL_ACCESSIBILITY").is_some() {
                1
            } else {
                0
            },
        };

        let engine = (api.engine_create)(&properties);
        if engine.is_null() {
            eprintln!("nyadesk: the session engine could not be created");
            return None;
        }
        trace("session: engine created");

        let controller_create = api.controller_create;
        let controller_view = api.controller_view;
        let view_hwnd = api.view_hwnd;
        let controller_engine = api.controller_engine;
        let next_frame = api.next_frame;
        let controller_redraw = api.controller_redraw;
        let class_name = wide("NYADESK_SHELL_WINDOW");
        let title_wide = wide(title);
        let shell = Box::into_raw(Box::new(Shell {
            api,
            controller: null_mut(),
            engine,
            child: null_mut(),
            is_main: false,
        }));

        let hwnd = CreateWindowExW(
            0,
            class_name.as_ptr(),
            title_wide.as_ptr(),
            WS_POPUP | WS_THICKFRAME | WS_SYSMENU | WS_MINIMIZEBOX | WS_MAXIMIZEBOX | WS_CLIPCHILDREN,
            CW_USEDEFAULT,
            CW_USEDEFAULT,
            width,
            height,
            null_mut(),
            null_mut(),
            GetModuleHandleW(null()) as *mut c_void,
            shell as *const c_void,
        );
        if hwnd.is_null() {
            eprintln!("nyadesk: the session window could not be created");
            drop(Box::from_raw(shell));
            return None;
        }
        update_theme(hwnd);

        let rect = client_rect(hwnd);
        let controller = (controller_create)(rect.right - rect.left, rect.bottom - rect.top, engine);
        if controller.is_null() {
            eprintln!("nyadesk: the session view could not be created");
            DestroyWindow(hwnd);
            return None;
        }

        let view = (controller_view)(controller);
        let child = (view_hwnd)(view);
        let state = &mut *shell;
        state.controller = controller;
        state.child = child;
        state.engine = (controller_engine)(controller);

        SetParent(child, hwnd);
        fill_child(hwnd, child);
        SetFocus(child);
        (next_frame)(state.engine, Some(on_first_frame), hwnd as *mut c_void);
        (controller_redraw)(controller);
        trace("session: window ready");
        Some(hwnd)
    }
}

const SHELL_WINDOW_CLASS: &str = "NYADESK_SHELL_WINDOW";
const SHELL_SINGLE_INSTANCE_MUTEX: &str = "Local\\NyaDesk.Shell.SingleInstance";

/// Creates the per-session mutex that marks the primary shell process. `None`
/// means another instance already owns it; `Some(handle)` must stay alive for
/// the lifetime of the process (the OS releases it on exit).
unsafe fn acquire_single_instance(name: &str) -> std::result::Result<Option<HANDLE>, u32> {
    let name = wide(name);
    let handle = unsafe { CreateMutexW(null(), FALSE, name.as_ptr()) };
    if handle.is_null() {
        return Err(unsafe { GetLastError() });
    }
    if unsafe { GetLastError() } == ERROR_ALREADY_EXISTS {
        // This is just another handle to the existing mutex, not ownership of
        // a new instance; release it before leaving.
        unsafe { CloseHandle(handle) };
        return Ok(None);
    }
    Ok(Some(handle))
}

/// Brings the primary window back. The primary may still be registering its
/// window class, so retry briefly before giving up; activation is best effort.
unsafe fn activate_existing_shell() {
    let class_name = wide(SHELL_WINDOW_CLASS);
    for _ in 0..40 {
        let hwnd = unsafe { FindWindowW(class_name.as_ptr(), null()) };
        if !hwnd.is_null() {
            unsafe {
                ShowWindow(hwnd, SW_RESTORE);
                SetForegroundWindow(hwnd);
            }
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
}

pub fn run() {
    unsafe {
        trace("run: enter");
        // One shell per user session: a second process would otherwise create
        // a second tray icon, a second Flutter engine and a second host daemon.
        let _single_instance = match acquire_single_instance(SHELL_SINGLE_INSTANCE_MUTEX) {
            Ok(Some(handle)) => handle,
            Ok(None) => {
                trace("run: another shell instance is already running");
                activate_existing_shell();
                std::process::exit(0);
            }
            Err(code) => {
                eprintln!("nyadesk: single-instance guard could not be created ({code})");
                std::process::exit(1);
            }
        };
        spawn_stall_watchdog();
        SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        CoInitializeEx(null(), COINIT_APARTMENTTHREADED as u32);

        let Some(api) = Api::load() else {
            eprintln!("nyadesk: flutter_windows.dll could not be loaded next to nyadesk.exe");
            std::process::exit(1);
        };

        trace("run: flutter api loaded");
        let module = GetModuleHandleW(null());
        let instance = module as *mut c_void;

        let controller_create = api.controller_create;
        let controller_view = api.controller_view;
        let view_hwnd = api.view_hwnd;
        let controller_engine = api.controller_engine;
        let next_frame = api.next_frame;
        let controller_redraw = api.controller_redraw;
        let class_name = wide(SHELL_WINDOW_CLASS);
        let cursor = LoadCursorW(null_mut(), IDC_ARROW);
        let window_class = WNDCLASSW {
            style: CS_HREDRAW | CS_VREDRAW,
            lpfnWndProc: Some(wnd_proc),
            cbClsExtra: 0,
            cbWndExtra: 0,
            hInstance: instance,
            hIcon: null_mut(),
            hCursor: cursor,
            hbrBackground: null_mut(),
            lpszMenuName: null(),
            lpszClassName: class_name.as_ptr(),
        };
        if RegisterClassW(&window_class) == 0 {
            eprintln!("nyadesk: window class registration failed");
            std::process::exit(1);
        }

        trace("run: window class registered");
        let arguments: Vec<std::ffi::CString> = std::env::args()
            .skip(1)
            .filter_map(|arg| std::ffi::CString::new(arg).ok())
            .collect();
        let argument_refs: Vec<*const i8> = arguments.iter().map(|arg| arg.as_ptr()).collect();

        // Absolute paths. The bundle name alone is resolved against whatever
        // directory the process happens to start in, and when that resolution
        // misses, the engine still boots Dart off app.so: every asset lookup
        // fails silently, MaterialIcons never registers, and each icon falls
        // back to a .notdef box.
        let install_root = std::env::current_exe()
            .ok()
            .and_then(|exe| exe.parent().map(|dir| dir.to_path_buf()))
            .map(|dir| dir.to_string_lossy().to_string())
            .unwrap_or_else(|| ".".to_string());
        // `assets_path` names the directory that directly holds AssetManifest.bin
        // and FontManifest.json -- that is `data\flutter_assets`, not `data`.
        // Point it one level too high and the engine still boots Dart off
        // app.so, then every asset lookup fails silently: MaterialIcons never
        // registers and each icon renders as a .notdef box while text survives
        // through the system fallback.
        let assets = wide(&format!("{install_root}\\data\\flutter_assets"));
        let icu = wide(&format!("{install_root}\\data\\icudtl.dat"));
        let aot = wide(&format!("{install_root}\\data\\app.so"));

        let properties = EngineProperties {
            assets_path: assets.as_ptr(),
            icu_data_path: icu.as_ptr(),
            aot_library_path: aot.as_ptr(),
            dart_entrypoint: null(),
            dart_entrypoint_argc: argument_refs.len() as i32,
            dart_entrypoint_argv: argument_refs.as_ptr(),
            gpu_preference: 0,
            // Selection 1 is `RunOnPlatformThread` in flutter_windows.h: the Dart
            // event loop shares the thread owning the message loop, so a slow
            // Dart task freezes the window and Windows marks it "not responding".
            // The enum is 0 = Default, 1 = RunOnPlatformThread, 2 =
            // RunOnSeparateThread. This value is intentional for now; the old
            // comment had the labels reversed.
            ui_thread_policy: 1,
            // Screen-reader support stays off unless a diagnostic run asks for
            // it; enabling it publishes the whole widget tree over UIA.
            accessibility_mode: if std::env::var_os("NYADESK_SHELL_ACCESSIBILITY").is_some() {
                1
            } else {
                0
            },
        };

        let engine = (api.engine_create)(&properties);
        if engine.is_null() {
            eprintln!("nyadesk: the Flutter engine could not be created");
            std::process::exit(1);
        }

        trace("run: engine created");
        let title = wide("NyaDesk");
        let point = POINT { x: 10, y: 10 };
        let monitor = MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST);
        let mut dpi = (api.dpi_for_monitor)(monitor as *mut c_void);
        if dpi == 0 {
            dpi = 96;
        }
        let factor = dpi as f64 / 96.0;

        // Keep the default 1280x720 logical size, but never grow past the
        // monitor's work area: at 150% scaling a bare 1280x720 would be
        // 1898x1024 physical pixels and would hang off the screen.
        let mut monitor_info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        let mut width = scale(980, factor);
        let mut height = scale(660, factor);
        let mut left = scale(10, factor);
        let mut top = scale(10, factor);
        if GetMonitorInfoW(monitor, &mut monitor_info) != 0 {
            let work_width = monitor_info.rcWork.right - monitor_info.rcWork.left;
            let work_height = monitor_info.rcWork.bottom - monitor_info.rcWork.top;
            let limit_width = (f64::from(work_width) * 0.92) as i32;
            let limit_height = (f64::from(work_height) * 0.92) as i32;
            width = width.min(limit_width);
            height = height.min(limit_height);
            left = monitor_info.rcWork.left + (work_width - width) / 2;
            top = monitor_info.rcWork.top + (work_height - height) / 2;
        }
        trace(&format!("run: window box {width}x{height} at {left},{top}"));

        let controller_create = api.controller_create;
        let controller_view = api.controller_view;
        let view_hwnd = api.view_hwnd;
        let controller_engine = api.controller_engine;
        let next_frame = api.next_frame;
        let controller_redraw = api.controller_redraw;
        let controller_destroy = api.controller_destroy;

        let shell = Box::into_raw(Box::new(Shell {
            api,
            controller: null_mut(),
            engine,
            child: null_mut(),
            is_main: true,
        }));

        trace("run: creating window");
        let hwnd = CreateWindowExW(
            0,
            class_name.as_ptr(),
            title.as_ptr(),
            WS_POPUP | WS_THICKFRAME | WS_SYSMENU | WS_MINIMIZEBOX | WS_MAXIMIZEBOX | WS_CLIPCHILDREN,
            left,
            top,
            width,
            height,
            null_mut(),
            null_mut(),
            instance,
            shell as *const c_void,
        );
        if hwnd.is_null() {
            eprintln!("nyadesk: the window could not be created");
            std::process::exit(1);
        }
        trace("run: window created");
        MAIN_HWND.store(hwnd as isize, Ordering::Release);
        update_theme(hwnd);
        // Registered at start-up rather than on the first hide: the icon is the
        // only way back into a hidden window, and a user who hides the window
        // before the engine has drawn a frame must still find it in the tray.
        add_tray_icon(hwnd);

        let rect = client_rect(hwnd);
        trace(&format!(
            "run: client rect {}x{}",
            rect.right - rect.left,
            rect.bottom - rect.top
        ));
        trace("run: controller creating");
        let controller = (controller_create)(rect.right - rect.left, rect.bottom - rect.top, engine);
        if controller.is_null() {
            eprintln!("nyadesk: the Flutter view could not be created");
            DestroyWindow(hwnd);
            std::process::exit(1);
        }
        trace("run: controller created");

        let view = (controller_view)(controller);
        let child = (view_hwnd)(view);
        trace(&format!("run: child view {:p}", child));
        let state = &mut *shell;
        state.controller = controller;
        state.child = child;
        state.engine = (controller_engine)(controller);

        trace("run: attaching child view");
        let previous_parent = SetParent(child, hwnd);
        trace(&format!("run: set parent -> previous {:p}", previous_parent));
        fill_child(hwnd, child);
        let child_rect = window_rect(child);
        trace(&format!(
            "run: child rect {}x{} at {},{}",
            child_rect.right - child_rect.left,
            child_rect.bottom - child_rect.top,
            child_rect.left,
            child_rect.top
        ));
        SetFocus(child);

        (next_frame)(state.engine, Some(on_first_frame), hwnd as *mut c_void);
        (controller_redraw)(controller);

        trace("run: entering message loop");
        let mut message = MSG::default();
        while GetMessageW(&mut message, null_mut(), 0, 0) > 0 {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }

        (controller_destroy)(controller);
        let _ = Box::from_raw(shell);
        CoUninitialize();
        drop(arguments);
    }
}

const _: () = ();

#[allow(dead_code)]
fn unused_hkey_ty(_: HKEY) {}

#[allow(dead_code)]
const _: WINDOW_EX_STYLE = 0;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn single_instance_mutex_allows_only_one_owner() {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let name = format!(
            "Local\\NyaDesk-shell-test-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        );
        let first = unsafe { acquire_single_instance(&name) }
            .expect("the first guard must be created")
            .expect("the first guard must own the name");
        assert!(
            unsafe { acquire_single_instance(&name) }
                .expect("opening the existing mutex must succeed")
                .is_none(),
            "a second shell must not acquire the guard"
        );
        unsafe { CloseHandle(first) };
        let again = unsafe { acquire_single_instance(&name) }
            .expect("the guard must be re-creatable")
            .expect("the name is free once the owner exits");
        unsafe { CloseHandle(again) };
    }
}
