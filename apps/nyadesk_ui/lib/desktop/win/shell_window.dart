/// Window-level polish the shell asks for at start-up.
///
/// Windows answers with [Win32Window]; Linux and macOS rely on the runner's own
/// window manager, which already sizes and themes the frame, so they get a no-op
/// that keeps the call sites identical.
abstract interface class ShellWindow {
  /// False when the native window could not be found (wrong build, early call).
  bool get isValid;

  /// Dark title bar, where the platform has one.
  void useDarkMode();

  /// Rounded corners, where the platform supports them.
  void roundCorners();

  /// Sizes the window once the engine knows the real device pixel ratio.
  void centreAndResize(int width, int height, {double devicePixelRatio = 1.0});

  /// Runs [callback] when the window is about to be destroyed.
  ///
  /// The shell uses it to release the daemon pipe before the engine joins the
  /// isolate that is blocked reading from it.
  ///
  /// Returning true from [callback] cancels the close: the shell stays in the
  /// tray instead of the window being destroyed. [forced] is true when the
  /// close came from the tray menu's Quit, which may never be cancelled.
  void onClosing(bool Function(bool forced) callback);

  /// Hides the window into the system tray, where the platform has one.
  ///
  /// Unlike closing the window this keeps the process, the engine and the
  /// daemon connection alive, so the next click on the tray icon is instant.
  void hideToTray();

  /// Enters or leaves full screen, covering the taskbar.
  void setFullScreen(bool on);
}

/// Stand-in used on platforms without the Win32 layer.
final class NoopShellWindow implements ShellWindow {
  const NoopShellWindow();

  @override
  bool get isValid => true;

  @override
  void useDarkMode() {}

  @override
  void roundCorners() {}

  @override
  void centreAndResize(int width, int height, {double devicePixelRatio = 1.0}) {}

  @override
  void onClosing(bool Function(bool forced) callback) {}

  @override
  void hideToTray() {}

  @override
  void setFullScreen(bool on) {}
}
