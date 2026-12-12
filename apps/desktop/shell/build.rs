//! Embeds the Windows icon and version resource into the shell executable.
//!
//! The C++ runner used to supply these through `Runner.rc`. With the runner
//! gone, the shell has to carry them itself: the installer reads the product
//! version out of the exe, and Explorer draws the taskbar and window icons from
//! the embedded resource.

#[cfg(windows)]
fn main() {
    println!("cargo:rerun-if-changed=resources/app_icon.ico");
    println!("cargo:rerun-if-changed=build.rs");

    let mut resource = winresource::WindowsResource::new();
    resource.set_icon("resources/app_icon.ico");
    resource.set("ProductName", "NyaDesk");
    resource.set("FileDescription", "NyaDesk remote desktop");
    resource.set("OriginalFilename", "nyadesk.exe");
    resource.set("InternalName", "nyadesk");
    // 4.1c per-monitor-v2 DPI awareness in the manifest, matching what the
    // C++ runner declared, so Windows does not bitmap-stretch the window before
    // our own SetProcessDpiAwarenessContext call runs.
    resource.set_manifest(
        r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <assemblyIdentity version="1.0.0.0" processorArchitecture="*" name="NyaDesk.Shell" type="win32"/>
  <application xmlns="urn:schemas-microsoft-com:asm.v3">
    <windowsSettings>
      <dpiAware xmlns="http://schemas.microsoft.com/SMI/2005/WindowsSettings">true/pm</dpiAware>
      <dpiAwareness xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">permonitorv2</dpiAwareness>
      <longPathAware xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">true</longPathAware>
    </windowsSettings>
  </application>
  <compatibility xmlns="urn:schemas-microsoft-com:compatibility.v1">
    <application>
      <supportedOS Id="{8e0f7a12-bfb3-4fe8-b9a5-48fd50a15a9a}"/>
    </application>
  </compatibility>
</assembly>
"#,
    );

    if let Err(error) = resource.compile() {
        panic!("failed to embed the Windows resource: {error}");
    }
}

#[cfg(not(windows))]
fn main() {
    // The icon and version resource are a Windows PE concept; the Linux and
    // macOS shells get their metadata from the bundle and the desktop entry.
}
