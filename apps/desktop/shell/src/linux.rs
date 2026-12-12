//! Linux host for the Flutter engine, built on `flutter_linux_gtk`'s C API.
//!
//! This replaces Flutter's C++ `linux/runner`: that runner only created a
//! `GtkApplicationWindow`, dropped an `FlView` into it and showed it. The same
//! job is done here with gtk-rs, so no C++ is compiled or shipped.
//!
//! `libflutter_linux_gtk.so` is loaded at runtime rather than linked, so the
//! shell keeps working when the bundle's `lib/` directory holds a different
//! engine build than the one it was compiled against.

use std::ffi::{CStr, CString, c_char, c_int, c_void};
use std::path::{Path, PathBuf};

use glib::translate::FromGlibPtrNone;
use gtk::prelude::*;

/// Opaque `FlDartProject`.
#[repr(C)]
struct FlDartProject {
    _private: [u8; 0],
}

/// Opaque `FlView` (a `GtkBox` subclass).
#[repr(C)]
struct FlView {
    _private: [u8; 0],
}

/// Function pointers resolved out of `libflutter_linux_gtk.so`.
struct Api {
    project_new: unsafe extern "C" fn() -> *mut FlDartProject,
    project_set_assets_path: unsafe extern "C" fn(*mut FlDartProject, *const c_char),
    project_set_icu_data_path: unsafe extern "C" fn(*mut FlDartProject, *const c_char),
    project_set_aot_library_path: unsafe extern "C" fn(*mut FlDartProject, *const c_char),
    project_set_dart_entrypoint_arguments:
        unsafe extern "C" fn(*mut FlDartProject, c_int, *mut *mut c_char),
    view_new: unsafe extern "C" fn(*mut FlDartProject) -> *mut FlView,
}

impl Api {
    /// Resolve the engine entry points, preferring the copy beside the exe.
    fn load(lib_dir: &Path) -> Option<Self> {
        let bundled = lib_dir.join("libflutter_linux_gtk.so");
        let handle = if bundled.exists() {
            unsafe { open(bundled.to_string_lossy().as_bytes()) }
        } else {
            unsafe { open(c"libflutter_linux_gtk.so".to_bytes()) }
        };
        if handle.is_null() {
            return None;
        }

        unsafe {
            Some(Self {
                project_new: symbol(handle, c"fl_dart_project_new")?,
                project_set_assets_path: symbol(handle, c"fl_dart_project_set_assets_path")?,
                project_set_icu_data_path: symbol(handle, c"fl_dart_project_set_icu_data_path")?,
                project_set_aot_library_path: symbol(
                    handle,
                    c"fl_dart_project_set_aot_library_path",
                )?,
                project_set_dart_entrypoint_arguments: symbol(
                    handle,
                    c"fl_dart_project_set_dart_entrypoint_arguments",
                )?,
                view_new: symbol(handle, c"fl_view_new")?,
            })
        }
    }
}

unsafe fn open(name: &[u8]) -> *mut c_void {
    let name = CString::new(name).ok();
    match name {
        Some(name) => unsafe { libc::dlopen(name.as_ptr(), libc::RTLD_NOW | libc::RTLD_LOCAL) },
        None => std::ptr::null_mut(),
    }
}

unsafe fn symbol<T>(handle: *mut c_void, name: &CStr) -> Option<T> {
    let address = unsafe { libc::dlsym(handle, name.as_ptr()) };
    if address.is_null() {
        return None;
    }
    Some(unsafe { std::mem::transmute_copy::<*mut c_void, T>(&address) })
}

fn shell_root() -> PathBuf {
    std::env::current_exe()
        .ok()
        .and_then(|exe| exe.parent().map(Path::to_path_buf))
        .unwrap_or_else(|| PathBuf::from("."))
}

/// `$ORIGIN`-relative layout produced by `flutter build linux`:
/// `nyadesk`, `data/{flutter_assets,icudtl.dat}`, `lib/{libapp.so,...}`.
fn engine_paths() -> (PathBuf, PathBuf, PathBuf) {
    let root = shell_root();
    (
        root.join("data/flutter_assets"),
        root.join("data/icudtl.dat"),
        root.join("lib/libapp.so"),
    )
}

pub fn run() {
    let (assets, icu, aot) = engine_paths();
    let lib_dir = shell_root().join("lib");

    let Some(api) = Api::load(&lib_dir) else {
        eprintln!("nyadesk: libflutter_linux_gtk.so could not be loaded");
        std::process::exit(1);
    };

    let assets = CString::new(assets.to_string_lossy().as_bytes()).ok();
    let icu = CString::new(icu.to_string_lossy().as_bytes()).ok();
    let aot = CString::new(aot.to_string_lossy().as_bytes()).ok();

    let project = unsafe {
        let project = (api.project_new)();
        if let Some(value) = assets.as_ref() {
            (api.project_set_assets_path)(project, value.as_ptr());
        }
        if let Some(value) = icu.as_ref() {
            (api.project_set_icu_data_path)(project, value.as_ptr());
        }
        if let Some(value) = aot.as_ref() {
            (api.project_set_aot_library_path)(project, value.as_ptr());
        }
        // Forward our own argv (minus argv[0]) so `--profile=...` style flags
        // reach Dart through NYADESK_PROFILE's String.fromEnvironment fallback
        // path exactly as they do on Windows.
        let mut argv: Vec<CString> = std::env::args()
            .skip(1)
            .filter_map(|argument| CString::new(argument).ok())
            .collect();
        let mut pointers: Vec<*mut c_char> =
            argv.iter_mut().map(|argument| argument.as_ptr() as *mut c_char).collect();
        (api.project_set_dart_entrypoint_arguments)(
            project,
            pointers.len() as c_int,
            pointers.as_mut_ptr(),
        );
        project
    };

    let application = gtk::Application::new(Some("io.nyadesk.NyaDesk"), Default::default());
    let view_new = api.view_new;
    application.connect_activate(move |application| {
        let window = gtk::ApplicationWindow::new(application);
        window.set_title("NyaDesk");
        window.set_default_size(980, 660);
        window.set_icon_name(Some("nyadesk"));
        if let Some(settings) = gtk::Settings::default() {
            settings.set_property("gtk-application-prefer-dark-theme", true);
        }

        let view = unsafe {
            let view = view_new(project);
            if view.is_null() {
                eprintln!("nyadesk: fl_view_new returned null");
                std::process::exit(1);
            }
            gtk::Widget::from_glib_none(view as *mut gtk::ffi::GtkWidget)
        };
        window.add(&view);
        window.show_all();
        view.grab_focus();
    });

    let status = application.run();
    if status != glib::ExitCode::SUCCESS {
        eprintln!("nyadesk: GTK application exited with {status:?}");
        std::process::exit(1);
    }
}
