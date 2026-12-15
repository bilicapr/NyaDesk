import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nyadesk_ui/session_control.dart';
import 'package:nyadesk_ui/strings.dart';

import '../app/app_state.dart';
import '../app/theme.dart';
import '../media/session_input.dart';
import '../media/video_pipeline.dart';
import '../media/hid.dart';
import '../widgets/control_centre.dart';
import '../win/shell_window.dart';

/// Remote desktop surface: decodes daemon video packets through the Rust core,
/// paints them letterboxed, and forwards HID input back to the session.
class SessionPage extends StatefulWidget {
  const SessionPage({
    super.key,
    required this.controller,
    required this.window,
  });

  final AppController controller;

  /// The native window, for full screen and the tray-aware close.
  final ShellWindow window;

  @override
  State<SessionPage> createState() => _SessionPageState();
}

class _SessionPageState extends State<SessionPage> with WidgetsBindingObserver {
  final FocusNode _focus = FocusNode(debugLabel: 'remote-surface');

  StreamSubscription<Uint8List>? _video;
  VideoPipeline? _pipeline;
  late final SessionInput _input;
  String? _session;
  int? _fps, _kbps;
  /// Transport and role gate: a live controller-side session. Host sessions
  /// are rendered by the dedicated sharing view and never decode or accept input.
  bool get _transportUp =>
      _session != null &&
      widget.controller.sessionConnected &&
      widget.controller.sessionId == _session &&
      !widget.controller.isHostSession;

  /// The peer's screen may be watched (view permission still granted).
  bool get _connected => _transportUp && widget.controller.viewAllowed;

  /// Input and control commands are allowed: connected, view granted and
  /// control not revoked by `session.permission` / `control_revoked`.
  bool get _canControl => _connected && widget.controller.controlAllowed;
  ui.Image? _image;
  String? _error;
  int _decoded = 0;
  bool _hardware = false;
  Stream<Uint8List>? _attachedTo;

  /// Ctrl+Alt shortcut keys whose down was consumed, so their repeat and up
  /// events are consumed too even after a modifier is released.
  final Set<LogicalKeyboardKey> _heldShortcuts = {};

  /// Size of the viewport the picture is fitted into, in logical pixels.
  Size _viewport = Size.zero;

  /// Source size of the current frame, used for cursor normalisation.
  Size _source = Size.zero;

  Offset? _cursor;

  /// Control-centre state that lives only in the local view.
  bool _menuOpen = false;
  bool _fitWindow = true;
  late final SessionFullscreen _fullscreen;
  bool _networkOverlay = true;
  bool _ballAllowed = true;
  bool _lockOnDisconnect = false;
  bool _privacyScreen = false;
  int _fpsLimit = 60;
  int _bitrateLimit = 14000;
  String _resolution = 'native';
  String _codec = 'h264';

  /// Whether control was available on the previous build, so a revocation is
  /// noticed exactly once and held input is dropped without sending anything.
  bool _lastCanControl = false;

  /// What this shell can actually do, so the menu never offers a dead entry.
  static const SessionCapabilities _capabilities = SessionCapabilities(
    quality: true,
    screens: true,
    monitors: true,
    windowLayout: true,
    fullscreen: true,
    security: true,
    privacyScreen: true,
    clipboardSync: true,
    keyboard: true,
    networkOverlay: true,
    floatingBall: true,
    refreshVideo: true,
  );

  SessionSnapshot get _snapshot => SessionSnapshot(
    fps: _fpsLimit,
    bitrateKbps: _bitrateLimit,
    resolution: _resolution,
    codec: _codec,
    monitors: widget.controller.monitors,
    currentMonitor: widget.controller.currentMonitor,
    fitWindow: _fitWindow,
    fullscreen: _fullscreen.on,
    lockOnDisconnect: _lockOnDisconnect,
    privacyScreen: _privacyScreen,
    clipboardSync: widget.controller.clipboardSyncEnabled,
    networkOverlay: _networkOverlay,
    floatingBall: _ballAllowed,
    canControl: _canControl,
  );

  @override
  void initState() {
    super.initState();
    _fullscreen = SessionFullscreen(widget.window);
    final controller = widget.controller;
    // The menu reopens on the last encoder picks of this session, not on the
    // factory defaults; the controller survives the page being rebuilt.
    _fpsLimit = controller.requestedFps ?? _fpsLimit;
    _bitrateLimit = controller.requestedBitrate ?? _bitrateLimit;
    _resolution = controller.requestedResolution ?? _resolution;
    _codec = controller.requestedCodec ?? _codec;
    _input = SessionInput((event) => widget.controller.sendInput(event));
    WidgetsBinding.instance.addObserver(this);
    _focus.addListener(_focusChanged);
    _syncStream();
  }

  void _focusChanged() {
    if (!_focus.hasFocus) _releaseInput();
  }

  String _pick(String en, String zh, String tw, String ja) =>
      NyaStrings(Localizations.localeOf(context)).pick(en, zh, tw, ja);

  /// Shows a short error in the shell's snackbar, if the page is still mounted.
  void _report(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  /// Ends the session from this page. The controller clears the local view
  /// even when the RPC fails; the failure is still shown instead of escaping
  /// as an unhandled async error.
  Future<void> _hangUp() async {
    final messenger = mounted ? ScaffoldMessenger.maybeOf(context) : null;
    final prefix = _pick(
      'Could not end the session cleanly: ',
      '结束会话时出错：',
      '結束工作階段時出錯：',
      'セッションを終了できませんでした: ',
    );
    _setFullscreen(false);
    _releaseInput();
    try {
      await widget.controller.hangUp();
    } on Object catch (error) {
      final message = prefix + describeDaemonError(error);
      debugLog('hangUp failed: $error');
      if (messenger != null && messenger.mounted) {
        messenger.showSnackBar(SnackBar(content: Text(message)));
      }
    }
  }

  /// Sends one control-centre command to the host and reflects it locally.
  ///
  /// Everything that changes the remote encoder goes through
  /// `session.control`; the daemon forwards the whole params object, so the
  /// fields are the protocol's own names. Control-class commands are refused
  /// locally once control permission has been revoked.
  Future<void> _runCommand(SessionCommand command) async {
    final controller = widget.controller;
    final id = controller.sessionId;
    if (!_connected || id == null) return;
    final controlOnly = switch (command.kind) {
      'quality' || 'screen.next' || 'screen.index' => true,
      _ => false,
    };
    if (controlOnly && !_canControl) {
      _report(_pick(
        'View-only session: control actions are disabled.',
        '当前为仅观看模式，控制操作已禁用。',
        '目前為僅觀看模式，控制操作已停用。',
        '閲覧のみのセッションです。操作は無効になっています。',
      ));
      return;
    }
    final failedPrefix = _pick(
      'The remote device refused the action: ',
      '操作未生效：',
      '操作未生效：',
      '操作を適用できませんでした: ',
    );
    Future<bool> send(Map<String, dynamic> action) async {
      try {
        await controller.call('session.control', {'session_id': id, ...action});
        return true;
      } on Object catch (error) {
        debugLog('session.control $action failed: $error');
        _report(failedPrefix + describeDaemonError(error));
        return false;
      }
    }

    switch (command.kind) {
      case 'quality':
        final value = Map<String, dynamic>.from(command.value! as Map);
        final before = (_fpsLimit, _bitrateLimit, _resolution, _codec);
        _applyQuality(value);
        final applied = await send({'action': 'quality', ...value});
        if (!applied && mounted) {
          // The host refused the change: the menu must not keep showing it.
          setState(() {
            _fpsLimit = before.$1;
            _bitrateLimit = before.$2;
            _resolution = before.$3;
            _codec = before.$4;
          });
          controller.noteQuality(
            fps: before.$1,
            bitrateKbps: before.$2,
            resolution: before.$3,
            codec: before.$4,
          );
        }
      case 'screen.next':
        await send({'action': 'screen', 'next': true});
      case 'screen.index':
        await send({'action': 'screen', 'index': command.value});
      case 'window.fit':
        setState(() => _fitWindow = true);
      case 'window.actual':
        setState(() => _fitWindow = false);
      case 'window.fullscreen':
        _setFullscreen(!_fullscreen.on);
      case 'video.keyframe':
        // force_idr is view-level and stays available in a view-only session.
        await send({'action': 'force_idr'});
      case 'session.end':
        await _hangUp();
      case 'input.keyboard':
        if (_canControl) _focus.requestFocus();
      case 'file.send':
        // The transfer channel lands with the daemon-side sender; until then the
        // entry is hidden, so this only runs if capabilities said otherwise.
        break;
    }
  }

  /// Applies a new full-screen state to the page and the native window.
  void _setFullscreen(bool on) {
    if (!_fullscreen.set(on)) return;
    setState(() {});
  }

  void _applyQuality(Map<String, dynamic> value) {
    final fps = sessionInt(value['fps']);
    final bitrate = sessionInt(value['bitrate_kbps']);
    final resolution = value['resolution'] as String?;
    final codec = value['codec'] as String?;
    setState(() {
      _fpsLimit = fps ?? _fpsLimit;
      _bitrateLimit = bitrate ?? _bitrateLimit;
      _resolution = resolution ?? _resolution;
      _codec = codec ?? _codec;
    });
    widget.controller.noteQuality(
      fps: fps,
      bitrateKbps: bitrate,
      resolution: resolution,
      codec: codec,
    );
  }

  /// Turns a switch on or off, locally and on the host where it applies.
  /// Host-side switches roll back when the daemon refuses the change;
  /// clipboard sync is delegated to the controller, which only flips its state
  /// after the daemon accepted `clipboard_sync`.
  Future<void> _runToggle(SessionToggle toggle, bool value) async {
    final controller = widget.controller;
    final id = controller.sessionId;
    if (!_connected) return;
    switch (toggle) {
      case SessionToggle.networkOverlay:
        setState(() => _networkOverlay = value);
        return;
      case SessionToggle.floatingBall:
        setState(() => _ballAllowed = value);
        return;
      case SessionToggle.touchMode:
      case SessionToggle.audioMuted:
        return;
      case SessionToggle.lockOnDisconnect:
      case SessionToggle.privacyScreen:
      case SessionToggle.clipboardSync:
        break;
    }
    if (id == null || !_canControl) return;
    final failedPrefix = _pick(
      'The setting was not applied: ',
      '设置未生效：',
      '設定未生效：',
      '設定を適用できませんでした: ',
    );
    if (toggle == SessionToggle.clipboardSync) {
      try {
        await controller.setClipboardSync(value);
      } on Object catch (error) {
        debugLog('clipboard_sync failed: $error');
        _report(failedPrefix + describeDaemonError(error));
      }
      return;
    }
    final was = toggle == SessionToggle.lockOnDisconnect
        ? _lockOnDisconnect
        : _privacyScreen;
    setState(() {
      if (toggle == SessionToggle.lockOnDisconnect) {
        _lockOnDisconnect = value;
      } else {
        _privacyScreen = value;
      }
    });
    final action = toggle == SessionToggle.lockOnDisconnect
        ? {'action': 'lock_on_disconnect', 'enabled': value}
        : {'action': 'monitor_power', 'off': value};
    try {
      await controller.call('session.control', {'session_id': id, ...action});
    } on Object catch (error) {
      debugLog('session.control $action failed: $error');
      if (mounted) {
        setState(() {
          if (toggle == SessionToggle.lockOnDisconnect) {
            _lockOnDisconnect = was;
          } else {
            _privacyScreen = was;
          }
        });
      }
      _report(failedPrefix + describeDaemonError(error));
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _releaseInput();
  }

  void _releaseInput() {
    _heldShortcuts.clear();
    if (_canControl) {
      _input.releaseAll();
    } else {
      _input.reset();
    }
  }

  void _detach() {
    final previous = _pipeline;
    _pipeline = null;
    unawaited(_video?.cancel());
    _video = null;
    if (previous != null) unawaited(previous.dispose());
    _image?.dispose();
    _image = null;
    _source = Size.zero;
    _cursor = null;
    _error = null;
    _fps = _kbps = null;
    _hardware = false;
    _decoded = 0;
  }

  void _syncStream() {
    final controller = widget.controller;
    // A host session never decodes the shared screen, and a revoked view grant
    // tears the decoder down until the daemon restores it.
    final id = controller.sessionConnected &&
            controller.viewAllowed &&
            !controller.isHostSession
        ? controller.sessionId
        : null;
    final stream = id == null ? null : controller.videoFrames;
    if (_session == id && identical(_attachedTo, stream)) return;
    _releaseInput();
    _detach();
    _session = id;
    _attachedTo = stream;
    if (stream == null) return;
    late final VideoPipeline pipeline;
    bool current() => mounted && identical(_pipeline, pipeline) && _connected;
    void fail(Object error) {
      if (current()) setState(() => _error = error.toString());
    }

    pipeline = VideoPipeline(
      onFrame: (image, decoded, hardware) {
        if (!current()) {
          image.dispose();
          return;
        }
        final old = _image;
        setState(() {
          _image = image;
          _source = Size(image.width.toDouble(), image.height.toDouble());
          _error = null;
          _decoded = decoded;
          _hardware = hardware;
        });
        old?.dispose();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (current() && identical(_image, image)) pipeline.markPresented();
        });
      },
      onMetrics: (fps, kbps) {
        if (current()) {
          setState(() {
            _fps = fps;
            _kbps = kbps;
          });
        }
      },
      onError: fail,
      onNeedKey: () {
        if (current()) unawaited(widget.controller.requestVideoKeyframe());
      },
    );
    _pipeline = pipeline;
    _video = stream.listen(pipeline.add, onError: fail);
  }

  /// Geometry shared by the painter and the pointer mapping.
  SessionImageLayout get _layout => SessionImageLayout(
    viewport: _viewport,
    source: _source,
    fitWindow: _fitWindow,
  );

  /// Converts a viewport position into the 0..1 space the host expects.
  Offset? _normalise(Offset local) => _layout.toSource(local);

  void _sendMouseMove(Offset local) {
    if (!_canControl) return;
    final point = _normalise(local);
    if (point == null || point == _cursor) return;
    _cursor = point;
    unawaited(
      widget.controller.sendInput({
        'kind': 'mouse_move',
        'x': double.parse(point.dx.toStringAsFixed(5)),
        'y': double.parse(point.dy.toStringAsFixed(5)),
        'screen': 0,
      }),
    );
  }

  void _down(PointerDownEvent event) {
    if (!_canControl || _normalise(event.localPosition) == null) return;
    _focus.requestFocus();
    _sendMouseMove(event.localPosition);
    _input.pointerDown(event.pointer, event.buttons);
  }

  /// Control-centre accelerators, handled before the key reaches the remote.
  ///
  /// They must never be forwarded as well: the controlled desktop would see a
  /// stray "f" after every full-screen toggle.
  bool _runShortcut(KeyEvent event) {
    if (event is KeyUpEvent) return _heldShortcuts.remove(event.logicalKey);
    final command = switch (event.logicalKey) {
      LogicalKeyboardKey.keyF => SessionCommand.toggleFullscreen,
      LogicalKeyboardKey.arrowRight => SessionCommand.nextScreen,
      LogicalKeyboardKey.keyU => SessionCommand.refreshVideo,
      _ => null,
    };
    if (command == null) return false;
    if (event is KeyDownEvent) {
      final keyboard = HardwareKeyboard.instance;
      if (!keyboard.isControlPressed || !keyboard.isAltPressed) {
        // A stale entry from a lost key-up must not swallow this key's up.
        _heldShortcuts.remove(event.logicalKey);
        return false;
      }
      _heldShortcuts.add(event.logicalKey);
      unawaited(_runCommand(command));
      return true;
    }
    // A repeat still belongs to the shortcut once its down was consumed.
    return _heldShortcuts.contains(event.logicalKey);
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!_connected) return KeyEventResult.ignored;
    if (event is! KeyDownEvent &&
        event is! KeyUpEvent &&
        event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (_runShortcut(event)) return KeyEventResult.handled;
    // View-only: the feedback shortcut still works, remote input never does.
    if (!_canControl) return KeyEventResult.ignored;
    final code = Hid.forKey(event.logicalKey);
    if (code == 0) return KeyEventResult.ignored;
    if (event is! KeyRepeatEvent) _input.key(code, event is KeyDownEvent);
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    // The page put the window full screen; it must put it back, even when the
    // session ended and the shell is about to remove this page.
    _fullscreen.restore();
    WidgetsBinding.instance.removeObserver(this);
    _focus.removeListener(_focusChanged);
    _releaseInput();
    _detach();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    _syncStream();
    // A host session is this device being shared: it gets a status view, never
    // the controller surface (no decoder, pointer capture, or control centre).
    if (controller.isHostSession) {
      return _HostSharingView(controller: controller, onStop: _hangUp);
    }
    // Losing control mid-session must immediately drop held keys/buttons and
    // close the control centre; _releaseInput resets locally when control is
    // gone, so nothing is forwarded after the revocation.
    final canControl = _canControl;
    if (!canControl && _lastCanControl) {
      _releaseInput();
      _menuOpen = false;
    }
    _lastCanControl = canControl;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
      child: Column(
        children: [
          _SessionBar(
            controller: controller,
            decoded: _decoded,
            hardware: _hardware,
            fps: _fps,
            bitrate: _kbps,
            onHangUp: _hangUp,
          ),
          const SizedBox(height: 14),
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xFF04070D),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: context.nya.border),
              ),
              clipBehavior: Clip.antiAlias,
              child: _image == null
                  ? _EmptyStage(error: _error, controller: controller)
                  : Stack(
                      children: [
                        LayoutBuilder(
                          builder: (context, constraints) {
                            _viewport = constraints.biggest;
                            return _Surface(
                              viewport: _viewport,
                              fitWindow: _fitWindow,
                              image: _image!,
                              focus: _focus,
                              onKey: _onKey,
                              onMove: _sendMouseMove,
                              onExit: _releaseInput,
                              onDown: _down,
                              onDrag: (e) {
                                if (!_canControl) return;
                                _input.pointerMove(e.pointer, e.buttons);
                                _sendMouseMove(e.localPosition);
                              },
                              onUp: (e) {
                                if (_canControl) _input.pointerUp(e.pointer);
                              },
                              onScroll: (e) {
                                if (!_canControl ||
                                    _normalise(e.localPosition) == null) {
                                  return;
                                }
                                _sendMouseMove(e.localPosition);
                                _input.wheel(
                                  e.scrollDelta.dx,
                                  e.scrollDelta.dy,
                                );
                              },
                            );
                          },
                        ),
                        if (_networkOverlay && _connected)
                          Positioned(
                            left: 12,
                            bottom: 12,
                            child: ValueListenableBuilder<
                              Map<String, dynamic>
                            >(
                              valueListenable: controller.statsListenable,
                              builder: (context, stats, _) =>
                                  SessionNetworkBadge(
                                    latency:
                                        sessionInt(
                                          stats['rtt_ms'] ??
                                              stats['latency_ms'],
                                        ) ??
                                        -1,
                                    fps: _fps,
                                    bitrateKbps: _kbps,
                                    decoder: _hardware ? 'HW' : 'SW',
                                  ),
                            ),
                          ),
                        if (sessionBallVisible(
                              allowed: _ballAllowed,
                              fullscreen: _fullscreen.on,
                            ) &&
                            _connected)
                          Positioned(
                            right: 14,
                            bottom: 14,
                            child: SessionFloatingBall(
                              onPressed: () {
                                if (!_menuOpen) {
                                  unawaited(controller.refreshMonitors());
                                }
                                setState(() => _menuOpen = !_menuOpen);
                              },
                            ),
                          ),
                        if (_menuOpen && _connected)
                          ControlCentre(
                            groups: buildSessionGroups(
                              capabilities: _capabilities,
                              snapshot: _snapshot,
                              t: NyaStrings(Localizations.localeOf(context)),
                            ),
                            onCommand: (command) =>
                                unawaited(_runCommand(command)),
                            onToggle: (toggle, value) =>
                                unawaited(_runToggle(toggle, value)),
                            onDismiss: () => setState(() => _menuOpen = false),
                          ),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Where the picture sits inside the viewport, and how a pointer maps onto it.
///
/// The painter and the pointer normaliser share one instance of this class, so
/// "fit" and "actual size" can never paint one rectangle and hit-test another.
@immutable
class SessionImageLayout {
  const SessionImageLayout({
    required this.viewport,
    required this.source,
    required this.fitWindow,
  });

  /// Size of the area the picture is drawn into, in logical pixels.
  final Size viewport;

  /// Size of the frame itself, also in logical pixels.
  final Size source;

  /// True for contain, false for the 1:1 actual size.
  final bool fitWindow;

  bool get isReady => !viewport.isEmpty && !source.isEmpty;

  /// The picture's rectangle in viewport coordinates.
  ///
  /// Fit letterboxes the frame with a contain scale. Actual size keeps the
  /// source's dimensions and centres it, so the origin may be negative and the
  /// viewport clips the overflow.
  Rect get rect {
    if (!isReady) return Rect.zero;
    if (fitWindow) {
      final scale = math.min(
        viewport.width / source.width,
        viewport.height / source.height,
      );
      final width = source.width * scale;
      final height = source.height * scale;
      return Rect.fromLTWH(
        (viewport.width - width) / 2,
        (viewport.height - height) / 2,
        width,
        height,
      );
    }
    return Rect.fromLTWH(
      (viewport.width - source.width) / 2,
      (viewport.height - source.height) / 2,
      source.width,
      source.height,
    );
  }

  /// Converts a viewport position into 0..1 source coordinates, or null when
  /// the position is outside the picture (a letterbox, or clipped in 1:1).
  Offset? toSource(Offset local) {
    final box = rect;
    if (box.isEmpty || !box.contains(local)) return null;
    return Offset(
      ((local.dx - box.left) / box.width).clamp(0.0, 1.0),
      ((local.dy - box.top) / box.height).clamp(0.0, 1.0),
    );
  }
}

/// Whether the floating ball is drawn.
///
/// The ball is the only way into the control centre, so hiding it is a
/// full-screen affordance only: leaving full screen always restores the entry.
bool sessionBallVisible({required bool allowed, required bool fullscreen}) =>
    allowed || !fullscreen;

/// Owns the page's full-screen flag and the native call that mirrors it.
///
/// The window is only touched here, so leaving the page (or the session) cannot
/// forget to restore it, and [restore] never rebuilds: it is safe from
/// [State.dispose]. [ShellWindow.setFullScreen] already ignores a dead Win32
/// handle, and [NoopShellWindow] is a no-op.
class SessionFullscreen {
  SessionFullscreen(this.window);

  final ShellWindow window;
  bool _on = false;

  bool get on => _on;

  /// Applies [value]; false when it changed nothing.
  bool set(bool value) {
    if (_on == value) return false;
    _on = value;
    window.setFullScreen(value);
    return true;
  }

  /// Leaves full screen on the way out, without notifying any listener.
  void restore() {
    if (!_on) return;
    _on = false;
    window.setFullScreen(false);
  }
}

/// The interactive picture surface: pointer capture plus key forwarding.
class _Surface extends StatelessWidget {
  const _Surface({
    required this.viewport,
    required this.fitWindow,
    required this.image,
    required this.focus,
    required this.onKey,
    required this.onMove,
    required this.onDrag,
    required this.onExit,
    required this.onDown,
    required this.onUp,
    required this.onScroll,
  });

  final Size viewport;
  final bool fitWindow;
  final ui.Image image;
  final FocusNode focus;
  final KeyEventResult Function(FocusNode, KeyEvent) onKey;
  final void Function(Offset) onMove;
  final void Function(PointerMoveEvent) onDrag;
  final VoidCallback onExit;
  final void Function(PointerDownEvent) onDown;
  final void Function(PointerEvent) onUp;
  final void Function(PointerScrollEvent) onScroll;

  @override
  Widget build(BuildContext context) {
    final rect = SessionImageLayout(
      viewport: viewport,
      source: Size(image.width.toDouble(), image.height.toDouble()),
      fitWindow: fitWindow,
    ).rect;
    return Focus(
      focusNode: focus,
      onKeyEvent: onKey,
      child: MouseRegion(
        onEnter: (_) {
          focus.requestFocus();
        },
        onExit: (_) => onExit(),
        onHover: (event) => onMove(event.localPosition),
        cursor: SystemMouseCursors.precise,
        child: Listener(
          onPointerDown: onDown,
          onPointerUp: onUp,
          onPointerMove: onDrag,
          onPointerCancel: onUp,
          onPointerSignal: (event) {
            if (event is PointerScrollEvent) onScroll(event);
          },
          child: SizedBox.expand(
            // Actual size can extend past the viewport; ClipRect keeps the
            // overflow from painting over the page chrome.
            child: ClipRect(
              child: Stack(
                children: [
                  Positioned(
                    left: rect.left,
                    top: rect.top,
                    width: rect.width,
                    height: rect.height,
                    child: RawImage(image: image, fit: BoxFit.fill),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyStage extends StatelessWidget {
  const _EmptyStage({required this.error, required this.controller});

  final String? error;
  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: context.nya.surfaceRaised,
              border: Border.all(color: context.nya.borderStrong),
            ),
            child: Icon(
              Icons.desktop_windows_rounded,
              size: 30,
              color: context.nya.textMuted,
            ),
          ),
          const SizedBox(height: 18),
          Text(
            t.pick(
              'No remote picture yet',
              '还没有远程画面',
              '尚無遠端畫面',
              'リモート画面はまだありません',
            ),
            style: context.nya.title,
          ),
          const SizedBox(height: 8),
          Text(
            error ??
                t.pick(
                  'Enter the other device ID on the "Remote assistance" page to start a connection; the picture appears here once it is up.',
                  '在「远程协助」页输入对方设备 ID 发起连接，连接建立后画面会显示在这里。',
                  '在「遠端協助」頁面輸入對方的裝置 ID 發起連線，連線建立後畫面會顯示在這裡。',
                  '「リモートサポート」ページで相手のデバイス ID を入力して接続すると、接続後にここへ画面が表示されます。',
                ),
            textAlign: TextAlign.center,
            style: context.nya.body.copyWith(
              color: error == null ? context.nya.textMuted : context.nya.danger,
            ),
          ),
          const SizedBox(height: 18),
          StatusChip(
            label: _stateLabel(t, controller),
            color: context.nya.textMuted,
          ),
        ],
      ),
    );
  }

  static String _stateLabel(NyaStrings t, AppController controller) {
    final state = controller.sessionState['state'];
    return state == null
        ? t.pick('Waiting for a session', '等待会话', '等待工作階段', 'セッション待機中')
        : t.pick(
            'Session state: $state',
            '会话状态：$state',
            '工作階段狀態：$state',
            'セッション状態：$state',
          );
  }
}

class _SessionBar extends StatelessWidget {
  const _SessionBar({
    required this.controller,
    required this.decoded,
    required this.fps,
    required this.bitrate,
    required this.hardware,
    required this.onHangUp,
  });

  final AppController controller;
  final int decoded;
  final int? fps, bitrate;
  final bool hardware;
  final Future<void> Function() onHangUp;

  @override
  Widget build(BuildContext context) {
    // F-40: latency has its own listenable, so a 1 Hz stats tick repaints
    // only this bar instead of rebuilding the shell and every page.
    return ValueListenableBuilder<Map<String, dynamic>>(
      valueListenable: controller.statsListenable,
      builder: (context, stats, _) {
    final t = NyaStrings(Localizations.localeOf(context));
    final state = '${controller.sessionState['state'] ?? 'idle'}';
    final host = controller.isHostSession;
    final connected = controller.sessionConnected;
    final latency = stats['rtt_ms'] ?? stats['latency_ms'];
    final viewOnly =
        connected && !host && controller.viewAllowed && !controller.controlAllowed;
    return Panel(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      child: Row(
        children: [
          if (host) ...[
            // The controlled side has no remote decoder stats to show; it only
            // reports that this device is being shared right now.
            StatusChip(
              label: t.pick('Sharing', '被控中', '受控中', '共有中'),
              color: context.nya.accent,
              pulse: connected,
            ),
            const SizedBox(width: 12),
            StatusChip(label: state, color: context.nya.textMuted),
          ] else ...[
            StatusChip(
              label: connected ? t.text('connected') : state,
              color: connected ? context.nya.accent : context.nya.textMuted,
              pulse: connected,
            ),
            if (viewOnly) ...[
              const SizedBox(width: 10),
              StatusChip(
                label: t.pick('View only', '仅观看', '僅觀看', '閲覧のみ'),
                color: context.nya.textMuted,
              ),
            ],
            const SizedBox(width: 16),
            _Metric(
              label: t.pick('Decoded', '解码', '解碼', 'デコード'),
              value: '$decoded',
            ),
            _Metric(label: 'FPS', value: fps == null ? '—' : '$fps'),
            _Metric(
              label: t.pick('Bitrate', '码率', '位元率', 'ビットレート'),
              value: bitrate == null ? '—' : '${bitrate}kbps',
            ),
            _Metric(
              label: t.pick('Latency', '延迟', '延遲', '遅延'),
              value: latency == null ? '—' : '${latency}ms',
            ),
            _Metric(
              label: t.pick('Decoder', '解码器', '解碼器', 'デコーダー'),
              value: hardware
                  ? t.pick('Hardware', '硬件', '硬體', 'ハードウェア')
                  : t.pick('Software', '软件', '軟體', 'ソフトウェア'),
            ),
          ],
          const Spacer(),
          GhostButton(
            label: host
                ? t.pick('Stop sharing', '停止共享', '停止共享', '共有を停止')
                : t.pick('Disconnect', '断开', '中斷連線', '切断'),
            icon: host
                ? Icons.stop_screen_share_rounded
                : Icons.call_end_rounded,
            tone: context.nya.danger,
            onPressed: () => onHangUp(),
          ),
        ],
      ),
    );
      },
    );
  }
}

/// The controlled device's page: this desktop is sharing its screen.
///
/// A host session has no remote picture to decode and never accepts pointer or
/// keyboard forwarding, so it gets this status view instead of the controller
/// surface. Ending it goes through `session.stop_sharing` (see
/// `AppController.hangUp`); `session.close` is controller-only and would fail.
class _HostSharingView extends StatelessWidget {
  const _HostSharingView({required this.controller, required this.onStop});

  final AppController controller;
  final Future<void> Function() onStop;

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final state = '${controller.sessionState['state'] ?? 'idle'}';
    final incoming = controller.incoming;
    final peerName =
        controller.sessionState['from_name'] ?? incoming?['from_name'];
    final peerPlatform =
        controller.sessionState['from_platform'] ?? incoming?['from_platform'];
    final peer = [
      if (peerName != null && '$peerName'.isNotEmpty) '$peerName',
      if (peerPlatform != null && '$peerPlatform'.isNotEmpty) '$peerPlatform',
    ].join(' · ');
    return Padding(
      key: const Key('host-sharing-view'),
      padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
      child: Column(
        children: [
          _SessionBar(
            controller: controller,
            decoded: 0,
            hardware: false,
            fps: null,
            bitrate: null,
            onHangUp: onStop,
          ),
          const SizedBox(height: 14),
          Expanded(
            child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                color: context.nya.surface,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: context.nya.border),
              ),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 460),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 72,
                        height: 72,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: context.nya.surfaceRaised,
                          border: Border.all(color: context.nya.borderStrong),
                        ),
                        child: Icon(
                          Icons.screen_share_rounded,
                          size: 30,
                          color: context.nya.accent,
                        ),
                      ),
                      const SizedBox(height: 18),
                      Text(
                        t.pick(
                          'Screen is being shared',
                          '屏幕正在共享',
                          '螢幕正在共用',
                          '画面を共有しています',
                        ),
                        style: context.nya.title,
                      ),
                      if (peer.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(
                          peer,
                          textAlign: TextAlign.center,
                          style: context.nya.body.copyWith(
                            color: context.nya.text,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                      const SizedBox(height: 8),
                      Text(
                        t.pick(
                          'Another device is viewing or controlling this screen. Only you can end sharing from this device.',
                          '其他设备正在查看或控制此屏幕。只有在本机才能结束共享。',
                          '其他裝置正在檢視或控制此螢幕。只有在本機能結束共用。',
                          '別のデバイスがこの画面を表示または操作しています。共有はこのデバイスからのみ停止できます。',
                        ),
                        textAlign: TextAlign.center,
                        style: context.nya.body.copyWith(
                          color: context.nya.textMuted,
                        ),
                      ),
                      const SizedBox(height: 14),
                      StatusChip(
                        label: t.pick(
                          'Session state: $state',
                          '会话状态：$state',
                          '工作階段狀態：$state',
                          'セッション状態：$state',
                        ),
                        color: context.nya.textMuted,
                      ),
                      const SizedBox(height: 20),
                      GhostButton(
                        label: t.pick(
                          'Stop sharing',
                          '停止共享',
                          '停止共享',
                          '共有を停止',
                        ),
                        icon: Icons.stop_screen_share_rounded,
                        tone: context.nya.danger,
                        onPressed: () => onStop(),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Metric extends StatelessWidget {
  const _Metric({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(right: 22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: context.nya.label.copyWith(fontSize: 10.5)),
          const SizedBox(height: 3),
          Text(
            value,
            style: context.nya.body.copyWith(
              color: context.nya.text,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}
