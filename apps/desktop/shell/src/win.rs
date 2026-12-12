//! Windows host: a hand-written Win32 window that owns a Flutter view.
//!
//! Everything here goes through `windows-sys`, which is nothing but `extern`
//! declarations — no proc-macro crates, so the shell links on a bare toolchain.

use std::ffi::c_void;
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};

use windows_sys::Win32::Foundation::{
    FALSE, HWND, LPARAM, LRESULT, POINT, RECT, TRUE, WPARAM,
};
use windows_sys::Win32::Graphics::Dwm::{DwmSetWindowAttribute, DWMWA_USE_IMMERSIVE_DARK_MODE};
use windows_sys::Win32::Graphics::Gdi::{
    GetMonitorInfoW, MonitorFromPoint, MONITORINFO, MONITOR_DEFAULTTONEAREST,
};
use windows_sys::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED};
use windows_sys::Win32::System::LibraryLoader::{GetModuleHandleW, GetProcAddress, LoadLibraryW};
use windows_sys::Win32::System::Registry::{
    RegGetValueW, HKEY, HKEY_CURRENT_USER, RRF_RT_REG_DWORD,
};
use windows_sys::Win32::UI::HiDpi::{
    SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::SetFocus;
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, GetClientRect, GetMessageW,
    GetWindowLongPtrW, GetWindowRect, LoadCursorW, MoveWindow, PostQuitMessage, RegisterClassW,
    SetParent, SetWindowLongPtrW, SetWindowPos, ShowWindow, TranslateMessage, CREATESTRUCTW,
    CS_HREDRAW, CS_VREDRAW, GWLP_USERDATA, GWL_STYLE, IDC_ARROW, MSG, SWP_NOACTIVATE, SWP_NOZORDER,
    SW_SHOWNORMAL, WINDOW_EX_STYLE, WM_ACTIVATE, WM_DESTROY, WM_DPICHANGED,
    WM_DWMCOLORIZATIONCOLORCHANGED, WM_FONTCHANGE, WM_NCCREATE, WM_SIZE, WNDCLASSW,
    WS_OVERLAPPEDWINDOW, WS_VISIBLE,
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
                WM_DESTROY => {
                    PostQuitMessage(0);
                    return 0;
                }
                WM_DPICHANGED => {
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
                WM_ACTIVATE => {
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

pub fn run() {
    unsafe {
        trace("run: enter");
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

        let class_name = wide("NYADESK_SHELL_WINDOW");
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
            // `RunOnPlatformThread` (0) puts Dart's event loop on the thread that
            // owns the message loop, so one slow task in Dart freezes the window
            // and Windows marks it "not responding". `RunOnSeparateThread` (1)
            // keeps the two apart: the message loop stays live even when Dart is
            // busy, which is what a desktop shell needs.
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
        let mut width = scale(1280, factor);
        let mut height = scale(720, factor);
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
        }));

        trace("run: creating window");
        let hwnd = CreateWindowExW(
            0,
            class_name.as_ptr(),
            title.as_ptr(),
            WS_OVERLAPPEDWINDOW,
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
        update_theme(hwnd);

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
