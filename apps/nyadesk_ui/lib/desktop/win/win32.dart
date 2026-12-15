import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'shell_window.dart';

/// Thin Win32 layer for the borderless shell: drop the system caption, round
/// the corners, enable Mica, and hand drag regions back to `DefWindowProc`.
///
/// Everything here is optional polish. If a call fails on an older build the
/// window still works, so failures are reported instead of thrown.
final class Win32Window implements ShellWindow {
  Win32Window._(this._hwnd)
    : _user32 = DynamicLibrary.open('user32.dll'),
      _dwm = DynamicLibrary.open('dwmapi.dll') {
    _setTitleBar = _user32.lookupFunction<_SetLongNative, _SetLongDart>(
      'SetWindowLongPtrW',
    );
    _getLong = _user32.lookupFunction<_GetLongNative, _GetLongDart>(
      'GetWindowLongPtrW',
    );
    _setPos = _user32.lookupFunction<_SetPosNative, _SetPosDart>(
      'SetWindowPos',
    );
    _sendMessage = _user32.lookupFunction<_SendMessageNative, _SendMessageDart>(
      'SendMessageW',
    );
    _releaseCapture = _user32.lookupFunction<_VoidFn, _VoidFnDart>(
      'ReleaseCapture',
    );
    _dwmSet = _dwm.lookupFunction<_DwmSetNative, _DwmSetDart>(
      'DwmSetWindowAttribute',
    );
    _callWindowProc = _user32.lookupFunction<_CallProcNative, _CallProcDart>(
      'CallWindowProcW',
    );
  }

  factory Win32Window.attach({String title = 'NyaDesk'}) {
    final user32 = DynamicLibrary.open('user32.dll');
    final findWindow = user32
        .lookupFunction<_FindWindowNative, _FindWindowDart>('FindWindowW');
    final className = 'NYADESK_SHELL_WINDOW'.toNativeUtf16();
    final windowName = title.toNativeUtf16();
    try {
      final raw = findWindow(className, nullptr);
      final hwnd = raw == 0 ? findWindow(className, windowName) : raw;
      return Win32Window._(hwnd);
    } finally {
      malloc.free(className);
      malloc.free(windowName);
    }
  }

  static const int _gwlStyle = -16;
  static const int _wsCaption = 0x00C00000;
  static const int _wsThickFrame = 0x00040000;
  static const int _wsSysMenu = 0x00080000;
  static const int _wsMinimizeBox = 0x00020000;
  static const int _wsMaximizeBox = 0x00010000;
  static const int _swpNoMove = 0x0002;
  static const int _swpNoSize = 0x0001;
  static const int _swpNoZOrder = 0x0004;
  static const int _swpFrameChanged = 0x0020;
  static const int _wmNcLButtonDown = 0x00A1;
  static const int _htCaption = 2;
  static const int _dwmaUseImmersiveDarkMode = 20;
  static const int _dwmaWindowCornerPreference = 33;
  static const int _dwmaSystemBackdropType = 38;
  static const int _dwmaBorderColor = 34;
  static const int _wmClose = 0x0010;
  static const int _wmAppHide = 0x0400 + 5;
  static const int _gwlWndProc = -4;

  final int _hwnd;
  final DynamicLibrary _user32;
  final DynamicLibrary _dwm;
  late final _SetLongDart _setTitleBar;
  late final _GetLongDart _getLong;
  late final _SetPosDart _setPos;
  late final _SendMessageDart _sendMessage;
  late final _VoidFnDart _releaseCapture;
  late final _DwmSetDart _dwmSet;
  late final _CallProcDart _callWindowProc;

  @override
  bool get isValid => _hwnd != 0;

  /// Removes the caption and resize frame so Flutter can draw the whole shell.
  void makeBorderless() {
    if (!isValid) return;
    final style = _getLong(_hwnd, _gwlStyle);
    final stripped =
        style &
        ~(_wsCaption |
            _wsThickFrame |
            _wsSysMenu |
            _wsMinimizeBox |
            _wsMaximizeBox);
    _setTitleBar(_hwnd, _gwlStyle, stripped);
    _setPos(
      _hwnd,
      0,
      0,
      0,
      0,
      0,
      _swpNoMove | _swpNoSize | _swpNoZOrder | _swpFrameChanged,
    );
  }

  /// Hooks WM_CLOSE so the shell can release the daemon pipe while the window is
  /// still alive. The engine joins the pipe reader isolate on exit, and that
  /// isolate waits inside a blocking ReadFile, so a closed pipe is the only way
  /// the process leaves promptly.
  ///
  /// Returning true cancels the close: the window is hidden into the tray and
  /// the process keeps running. The tray menu's Quit sends WM_CLOSE with a
  /// non-zero wParam, which never cancels, so the pipe is still released on a
  /// real exit.
  @override
  void onClosing(bool Function(bool forced) callback) {
    if (!isValid) return;
    _closeRequested = callback;
    // Installing the same window procedure again would save our own
    // `_shellWindowProc` as the previous procedure and recurse forever when it
    // is chained (and re-assigning the former late final also threw).
    // Installing is idempotent per window; repeat calls only replace the hook.
    _chainedProc ??= _callWindowProc;
    _shellProc ??= NativeCallable<_WndProcNative>.isolateLocal(
      _shellWindowProc,
      exceptionalReturn: 0,
    );
    if (_previousProcs.containsKey(_hwnd)) return;
    final previous = _setTitleBar(
      _hwnd,
      _gwlWndProc,
      _shellProc!.nativeFunction.address,
    );
    // Record the entry even if SetWindowLongPtrW failed (0): repeating
    // onClosing must never install our own procedure as the "previous" one.
    _previousProcs[_hwnd] = previous;
  }

  /// Windows 11 rounded corners (DWMWCP_ROUND).
  @override
  void roundCorners({int preference = 2}) {
    final value = calloc<Int32>();
    try {
      value.value = preference;
      _dwmSet(_hwnd, _dwmaWindowCornerPreference, value.cast(), 4);
    } finally {
      calloc.free(value);
    }
  }

  /// Dark chrome for the (hidden) caption, which still tints the frame edge.
  @override
  void useDarkMode({bool dark = true}) {
    final value = calloc<Int32>();
    try {
      value.value = dark ? 1 : 0;
      _dwmSet(_hwnd, _dwmaUseImmersiveDarkMode, value.cast(), 4);
    } finally {
      calloc.free(value);
    }
  }

  /// `1` = none, `2` = Mica, `3` = Acrylic, `4` = Tabbed.
  void setBackdrop(int type) {
    final value = calloc<Int32>();
    try {
      value.value = type;
      _dwmSet(_hwnd, _dwmaSystemBackdropType, value.cast(), 4);
    } finally {
      calloc.free(value);
    }
  }

  /// Tints the 1px frame border with an `0x00BBGGRR` colour.
  void setBorderColor(int bgr) {
    final value = calloc<Uint32>();
    try {
      value.value = bgr;
      _dwmSet(_hwnd, _dwmaBorderColor, value.cast(), 4);
    } finally {
      calloc.free(value);
    }
  }

  /// Moves the window while the user drags the Flutter-drawn title bar.
  ///
  /// Kept for callers that want the system move loop; the caption bar drives
  /// [origin] and [moveTo] instead, because the move loop needs a non-client
  /// hit the embedding never produces for a borderless popup.
  void beginDrag() {
    if (!isValid) return;
    _releaseCapture();
    _sendMessage(_hwnd, _wmNcLButtonDown, _htCaption, 0);
  }

  /// The window's outer origin in physical pixels.
  ({int left, int top})? get origin {
    if (!isValid) return null;
    final getRect = _user32.lookupFunction<_GetRectNative, _GetRectDart>(
      'GetWindowRect',
    );
    final box = calloc<_Rect>();
    try {
      if (getRect(_hwnd, box) == 0) return null;
      return (left: box.ref.left, top: box.ref.top);
    } finally {
      calloc.free(box);
    }
  }

  /// Moves the window without resizing it or changing the z-order.
  void moveTo(int left, int top) {
    if (!isValid) return;
    _setPos(_hwnd, 0, left, top, 0, 0, _swpNoSize | _swpNoZOrder);
  }

  static const int _swMinimize = 6;
  static const int _swMaximize = 3;
  static const int _swRestore = 9;

  void minimize() => _showWindow(_swMinimize);

  /// Hides the window into the tray without closing it.
  ///
  /// The hide has to happen on the shell's message loop, so this posts the
  /// shell's own message rather than calling ShowWindow from the Dart thread:
  /// hiding a window that still owns the focused child leaves the engine
  /// drawing into an invisible surface until it is shown again.
  @override
  void hideToTray() {
    if (!isValid) return;
    _postMessage(_wmAppHide);
  }

  void toggleMaximize() => _showWindow(_isZoomed ? _swRestore : _swMaximize);
  void close() => _postMessage(_wmClose);

  /// Covers the monitor with the window, hiding the taskbar while it is on.
  ///
  /// The borderless shell has no caption to lose, so full screen is only a
  /// style change plus the monitor rect: `WS_POPUP` keeps
  /// `SetWindowPos` from clamping the window to the work area, which is what
  /// otherwise leaves the taskbar visible along the bottom edge.
  bool _fullScreen = false;

  bool get fullScreen => _fullScreen;

  @override
  void setFullScreen(bool on) {
    if (!isValid || on == _fullScreen) return;
    final user32 = DynamicLibrary.open('user32.dll');
    final monitor = user32
        .lookupFunction<_MonitorFromHandleNative, _MonitorFromHandleDart>(
          'MonitorFromWindow',
        );
    final monitorInfo = user32
        .lookupFunction<_GetMonitorInfoNative, _GetMonitorInfoDart>(
          'GetMonitorInfoW',
        );
    if (on) {
      _savedStyle = _getLong(_hwnd, _gwlStyle);
      _savedPlacement = _windowRect();
    }
    final style = on
        ? (_getLong(_hwnd, _gwlStyle) & ~_wsThickFrame) | _wsPopup
        : (_savedStyle ?? _getLong(_hwnd, _gwlStyle));
    _setTitleBar(_hwnd, _gwlStyle, style);
    final info = calloc<_MonitorInfo>();
    try {
      info.ref.cbSize = sizeOf<_MonitorInfo>();
      final mon = monitor(_hwnd, _monitorDefaultToNearest);
      if (on && mon != 0 && monitorInfo(mon, info) != 0) {
        _setPos(
          _hwnd,
          0,
          info.ref.monitorLeft,
          info.ref.monitorTop,
          info.ref.monitorRight - info.ref.monitorLeft,
          info.ref.monitorBottom - info.ref.monitorTop,
          _swpNoZOrder | _swpFrameChanged,
        );
      } else if (!on) {
        final saved = _savedPlacement;
        if (saved != null) {
          _setPos(
            _hwnd,
            0,
            saved.left,
            saved.top,
            saved.right - saved.left,
            saved.bottom - saved.top,
            _swpNoZOrder | _swpFrameChanged,
          );
        }
      }
    } finally {
      calloc.free(info);
    }
    _setPos(
      _hwnd,
      0,
      0,
      0,
      0,
      0,
      _swpNoMove | _swpNoSize | _swpNoZOrder | _swpFrameChanged,
    );
    _fullScreen = on;
    if (!on) {
      _savedStyle = null;
      _savedPlacement = null;
    }
  }

  static const int _wsPopup = 0x80000000;
  int? _savedStyle;
  ({int left, int top, int right, int bottom})? _savedPlacement;

  ({int left, int top, int right, int bottom})? _windowRect() {
    if (!isValid) return null;
    final getRect = _user32.lookupFunction<_GetRectNative, _GetRectDart>(
      'GetWindowRect',
    );
    final box = calloc<_Rect>();
    try {
      if (getRect(_hwnd, box) == 0) return null;
      return (
        left: box.ref.left,
        top: box.ref.top,
        right: box.ref.right,
        bottom: box.ref.bottom,
      );
    } finally {
      calloc.free(box);
    }
  }

  /// Resizes and centres the window in the work area of its monitor.
  ///
  /// The Flutter runner starts at 1280x720, which clips the two-column pages on
  /// a 125% DPI display, so the shell asks for its own comfortable size. Both
  /// the request and the work area are in physical pixels, so the caller's
  /// logical size is scaled by the window's DPI first.
  @override
  void centreAndResize(int width, int height, {double? devicePixelRatio}) {
    if (!isValid) return;
    final user32 = DynamicLibrary.open('user32.dll');
    final getRect = user32.lookupFunction<_GetRectNative, _GetRectDart>(
      'GetWindowRect',
    );
    final monitor = user32
        .lookupFunction<_MonitorFromHandleNative, _MonitorFromHandleDart>(
          'MonitorFromWindow',
        );
    final monitorInfo = user32
        .lookupFunction<_GetMonitorInfoNative, _GetMonitorInfoDart>(
          'GetMonitorInfoW',
        );
    final getDpi = user32.lookupFunction<_DpiNative, _DpiDart>(
      'GetDpiForWindow',
    );
    final rect = calloc<_Rect>();
    final info = calloc<_MonitorInfo>();
    try {
      // The window's own DPI wins over the engine's ratio: on a 150% display the
      // first post-frame callback still reports 1.0, and sizing from that
      // shrinks the window to 980 physical pixels, which clips the layout and
      // hides the bottom of the sidebar until the user drags it bigger.
      var dpi = 96;
      var answered = false;
      try {
        final reported = getDpi(_hwnd);
        if (reported >= 48 && reported <= 480) {
          dpi = reported;
          answered = true;
        }
      } on Object {
        answered = false;
      }
      final reportedRatio = devicePixelRatio;
      if (!answered &&
          reportedRatio != null &&
          reportedRatio >= 0.5 &&
          reportedRatio <= 5) {
        dpi = (reportedRatio * 96).round();
      }
      final wantW = width * dpi ~/ 96;
      final wantH = height * dpi ~/ 96;
      // `width`/`height` describe the client area, so grow the box by the frame
      // before placing it; otherwise the caption eats into the layout.
      var frameW = wantW;
      var frameH = wantH;
      try {
        final adjust = user32.lookupFunction<_AdjustNative, _AdjustDart>(
          'AdjustWindowRectExForDpi',
        );
        final box = calloc<_Rect>();
        try {
          box.ref.left = 0;
          box.ref.top = 0;
          box.ref.right = wantW;
          box.ref.bottom = wantH;
          final style = _getLong(_hwnd, _gwlStyle);
          final exStyle = _getLong(_hwnd, -20);
          if (adjust(box, style, 0, exStyle, dpi) != 0) {
            frameW = box.ref.right - box.ref.left;
            frameH = box.ref.bottom - box.ref.top;
          }
        } finally {
          calloc.free(box);
        }
      } on Object {
        // Older Windows builds lack the *ForDpi variant; the raw size is close
        // enough there.
      }
      info.ref.cbSize = sizeOf<_MonitorInfo>();
      final mon = monitor(_hwnd, _monitorDefaultToNearest);
      if (mon == 0 || monitorInfo(mon, info) == 0) {
        getRect(_hwnd, rect);
      } else {
        rect.ref.left = info.ref.workLeft;
        rect.ref.top = info.ref.workTop;
        rect.ref.right = info.ref.workRight;
        rect.ref.bottom = info.ref.workBottom;
      }
      final availW = rect.ref.right - rect.ref.left;
      final availH = rect.ref.bottom - rect.ref.top;
      final w = frameW > availW ? availW : frameW;
      final h = frameH > availH ? availH : frameH;
      final x = rect.ref.left + (availW - w) ~/ 2;
      final y = rect.ref.top + (availH - h) ~/ 2;
      _setPos(_hwnd, 0, x, y, w, h, _swpNoZOrder | _swpNoActivate);
    } finally {
      calloc.free(rect);
      calloc.free(info);
    }
  }

  static const int _monitorDefaultToNearest = 2;
  static const int _swpNoActivate = 0x0010;

  bool get _isZoomed {
    if (!isValid) return false;
    final user32 = DynamicLibrary.open('user32.dll');
    final isZoomed = user32
        .lookupFunction<_IntFromHandleNative, _IntFromHandleDart>('IsZoomed');
    return isZoomed(_hwnd) != 0;
  }

  void _showWindow(int command) {
    if (!isValid) return;
    final user32 = DynamicLibrary.open('user32.dll');
    final showWindow = user32
        .lookupFunction<_ShowWindowNative, _ShowWindowDart>('ShowWindow');
    showWindow(_hwnd, command);
  }

  void _postMessage(int message) {
    if (!isValid) return;
    final user32 = DynamicLibrary.open('user32.dll');
    final post = user32.lookupFunction<_SendMessageNative, _SendMessageDart>(
      'PostMessageW',
    );
    post(_hwnd, message, 0, 0);
  }
}

/// Process-wide window-procedure state: the shell owns a single window, and the
/// native callback must stay reachable (and therefore alive) for its lifetime.
NativeCallable<_WndProcNative>? _shellProc;
final Map<int, int> _previousProcs = <int, int>{};
bool Function(bool forced)? _closeRequested;
_CallProcDart? _chainedProc;

int _shellWindowProc(int hwnd, int message, int wParam, int lParam) {
  final previous = _previousProcs[hwnd];
  final chainedProc = _chainedProc;
  if (previous == null || previous == 0 || chainedProc == null) return 0;
  if (message == Win32Window._wmClose) {
    // The tray menu's Quit posts WM_CLOSE with a non-zero wParam, so that path
    // can never be turned into a hide; a plain WM_CLOSE is the close button,
    // which the settings may configure to hide the window instead.
    final forced = wParam != 0;
    final hook = _closeRequested;
    if (hook != null && hook(forced)) return 0;
    return chainedProc(previous, hwnd, message, wParam, lParam);
  }
  return chainedProc(previous, hwnd, message, wParam, lParam);
}

typedef _WndProcNative = IntPtr Function(IntPtr, Uint32, UintPtr, IntPtr);
typedef _CallProcNative =
    IntPtr Function(IntPtr, IntPtr, Uint32, UintPtr, IntPtr);
typedef _CallProcDart = int Function(int, int, int, int, int);

typedef _SetLongNative = IntPtr Function(IntPtr, Int32, IntPtr);
typedef _SetLongDart = int Function(int, int, int);

typedef _GetLongNative = IntPtr Function(IntPtr, Int32);
typedef _GetLongDart = int Function(int, int);

typedef _SetPosNative =
    Int32 Function(IntPtr, IntPtr, Int32, Int32, Int32, Int32, Uint32);
typedef _SetPosDart = int Function(int, int, int, int, int, int, int);

typedef _SendMessageNative = IntPtr Function(IntPtr, Uint32, UintPtr, IntPtr);
typedef _SendMessageDart = int Function(int, int, int, int);

typedef _VoidFn = Int32 Function();
typedef _VoidFnDart = int Function();

typedef _DwmSetNative = Int32 Function(IntPtr, Uint32, Pointer<Void>, Uint32);
typedef _DwmSetDart = int Function(int, int, Pointer<Void>, int);

typedef _FindWindowNative = IntPtr Function(Pointer<Utf16>, Pointer<Utf16>);
typedef _FindWindowDart = int Function(Pointer<Utf16>, Pointer<Utf16>);

typedef _IntFromHandleNative = Int32 Function(IntPtr);
typedef _IntFromHandleDart = int Function(int);

typedef _ShowWindowNative = Int32 Function(IntPtr, Int32);
typedef _ShowWindowDart = int Function(int, int);

typedef _GetRectNative = Int32 Function(IntPtr, Pointer<_Rect>);
typedef _GetRectDart = int Function(int, Pointer<_Rect>);

typedef _MonitorFromHandleNative = IntPtr Function(IntPtr, Uint32);
typedef _MonitorFromHandleDart = int Function(int, int);

typedef _GetMonitorInfoNative = Int32 Function(IntPtr, Pointer<_MonitorInfo>);
typedef _GetMonitorInfoDart = int Function(int, Pointer<_MonitorInfo>);

typedef _DpiNative = Uint32 Function(IntPtr);
typedef _DpiDart = int Function(int);

typedef _AdjustNative =
    Int32 Function(Pointer<_Rect>, Uint32, Int32, Uint32, Uint32);
typedef _AdjustDart = int Function(Pointer<_Rect>, int, int, int, int);

final class _Rect extends Struct {
  @Int32()
  external int left;
  @Int32()
  external int top;
  @Int32()
  external int right;
  @Int32()
  external int bottom;
}

final class _MonitorInfo extends Struct {
  @Uint32()
  external int cbSize;
  @Int32()
  external int monitorLeft;
  @Int32()
  external int monitorTop;
  @Int32()
  external int monitorRight;
  @Int32()
  external int monitorBottom;
  @Int32()
  external int workLeft;
  @Int32()
  external int workTop;
  @Int32()
  external int workRight;
  @Int32()
  external int workBottom;
  @Uint32()
  external int flags;
}
