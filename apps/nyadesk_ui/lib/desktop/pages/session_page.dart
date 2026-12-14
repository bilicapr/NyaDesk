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
  bool get _active =>
      _session != null &&
      widget.controller.sessionConnected &&
      widget.controller.sessionId == _session;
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
  bool _clipboardSync = false;
  int _fpsLimit = 60;
  int _bitrateLimit = 14000;
  String _resolution = 'native';
  String _codec = 'h264';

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
    clipboardSync: _clipboardSync,
    networkOverlay: _networkOverlay,
    floatingBall: _ballAllowed,
    canControl: _active,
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

  /// Sends one control-centre command to the host and reflects it locally.
  ///
  /// Everything that changes the remote encoder goes through
  /// `session.control`; the daemon forwards the whole params object, so the
  /// fields are the protocol's own names.
  Future<void> _runCommand(SessionCommand command) async {
    final controller = widget.controller;
    final id = controller.sessionId;
    Future<void> send(Map<String, dynamic> action) async {
      if (id == null) return;
      try {
        await controller.call('session.control', {'session_id': id, ...action});
      } on Object catch (error) {
        debugLog('session.control $action failed: $error');
      }
    }

    switch (command.kind) {
      case 'quality':
        final value = Map<String, dynamic>.from(command.value! as Map);
        _applyQuality(value);
        await send({'action': 'quality', ...value});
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
        await send({'action': 'force_idr'});
      case 'session.end':
        _setFullscreen(false);
        _releaseInput();
        await controller.hangUp();
      case 'input.keyboard':
        _focus.requestFocus();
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
  Future<void> _runToggle(SessionToggle toggle, bool value) async {
    final controller = widget.controller;
    final id = controller.sessionId;
    setState(() {
      switch (toggle) {
        case SessionToggle.lockOnDisconnect:
          _lockOnDisconnect = value;
        case SessionToggle.privacyScreen:
          _privacyScreen = value;
        case SessionToggle.clipboardSync:
          _clipboardSync = value;
        case SessionToggle.networkOverlay:
          _networkOverlay = value;
        case SessionToggle.floatingBall:
          _ballAllowed = value;
        case SessionToggle.touchMode:
        case SessionToggle.audioMuted:
          break;
      }
    });
    if (id == null) return;
    final action = switch (toggle) {
      SessionToggle.lockOnDisconnect => {
        'action': 'lock_on_disconnect',
        'enabled': value,
      },
      SessionToggle.privacyScreen => {'action': 'monitor_power', 'off': value},
      SessionToggle.clipboardSync => {
        'action': 'clipboard_sync',
        'enabled': value,
      },
      _ => null,
    };
    if (action == null) return;
    try {
      await controller.call('session.control', {'session_id': id, ...action});
    } on Object catch (error) {
      debugLog('session.control $action failed: $error');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _releaseInput();
  }

  void _releaseInput() {
    _heldShortcuts.clear();
    if (_active) {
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
    final id = controller.sessionConnected ? controller.sessionId : null;
    final stream = id == null ? null : controller.videoFrames;
    if (_session == id && identical(_attachedTo, stream)) return;
    _releaseInput();
    _detach();
    _session = id;
    _attachedTo = stream;
    if (stream == null) return;
    late final VideoPipeline pipeline;
    bool current() => mounted && identical(_pipeline, pipeline) && _active;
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
    if (!_active) return;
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
    if (!_active || _normalise(event.localPosition) == null) return;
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
    if (!_active) return KeyEventResult.ignored;
    if (event is! KeyDownEvent &&
        event is! KeyUpEvent &&
        event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (_runShortcut(event)) return KeyEventResult.handled;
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
            onHangUp: () {
              _setFullscreen(false);
              _releaseInput();
              return controller.hangUp();
            },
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
                                if (!_active) return;
                                _input.pointerMove(e.pointer, e.buttons);
                                _sendMouseMove(e.localPosition);
                              },
                              onUp: (e) {
                                if (_active) _input.pointerUp(e.pointer);
                              },
                              onScroll: (e) {
                                if (!_active ||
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
                        if (_networkOverlay && _active)
                          Positioned(
                            left: 12,
                            bottom: 12,
                            child: SessionNetworkBadge(
                              latency:
                                  sessionInt(
                                    controller.lastStats['rtt_ms'] ??
                                        controller.lastStats['latency_ms'],
                                  ) ??
                                  -1,
                              fps: _fps,
                              bitrateKbps: _kbps,
                              decoder: _hardware ? 'HW' : 'SW',
                            ),
                          ),
                        if (sessionBallVisible(
                              allowed: _ballAllowed,
                              fullscreen: _fullscreen.on,
                            ) &&
                            _active)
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
                        if (_menuOpen && _active)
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
    final t = NyaStrings(Localizations.localeOf(context));
    final state = '${controller.sessionState['state'] ?? 'idle'}';
    final connected = controller.sessionConnected;
    final stats = controller.lastStats;
    final latency = stats['rtt_ms'] ?? stats['latency_ms'];
    return Panel(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      child: Row(
        children: [
          StatusChip(
            label: connected ? t.text('connected') : state,
            color: connected ? context.nya.accent : context.nya.textMuted,
            pulse: connected,
          ),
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
          const Spacer(),
          GhostButton(
            label: t.pick('Disconnect', '断开', '中斷連線', '切断'),
            icon: Icons.call_end_rounded,
            tone: context.nya.danger,
            onPressed: () => onHangUp(),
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
