import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nyadesk_ui/strings.dart';

import '../app/app_state.dart';
import '../app/theme.dart';
import '../media/session_input.dart';
import '../media/video_pipeline.dart';
import '../media/hid.dart';

/// Remote desktop surface: decodes daemon video packets through the Rust core,
/// paints them letterboxed, and forwards HID input back to the session.
class SessionPage extends StatefulWidget {
  const SessionPage({super.key, required this.controller});

  final AppController controller;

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

  /// Size of the viewport the picture is fitted into, in logical pixels.
  Size _viewport = Size.zero;

  /// Source size of the current frame, used for cursor normalisation.
  Size _source = Size.zero;

  Offset? _cursor;

  @override
  void initState() {
    super.initState();
    _input = SessionInput((event) => widget.controller.sendInput(event));
    WidgetsBinding.instance.addObserver(this);
    _focus.addListener(_focusChanged);
    _syncStream();
  }

  void _focusChanged() {
    if (!_focus.hasFocus) _releaseInput();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _releaseInput();
  }

  void _releaseInput() {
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

  /// Rectangle the picture actually occupies inside the viewport.
  Rect get _imageRect {
    if (_viewport.isEmpty || _source.isEmpty) return Rect.zero;
    final scale = math.min(
      _viewport.width / _source.width,
      _viewport.height / _source.height,
    );
    final width = _source.width * scale;
    final height = _source.height * scale;
    return Rect.fromLTWH(
      (_viewport.width - width) / 2,
      (_viewport.height - height) / 2,
      width,
      height,
    );
  }

  /// Converts a viewport position into the 0..1 space the host expects.
  Offset? _normalise(Offset local) {
    final rect = _imageRect;
    if (rect.isEmpty || !rect.contains(local)) return null;
    return Offset(
      ((local.dx - rect.left) / rect.width).clamp(0.0, 1.0),
      ((local.dy - rect.top) / rect.height).clamp(0.0, 1.0),
    );
  }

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

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!_active) return KeyEventResult.ignored;
    if (event is! KeyDownEvent &&
        event is! KeyUpEvent &&
        event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final code = Hid.forKey(event.logicalKey);
    if (code == 0) return KeyEventResult.ignored;
    if (event is! KeyRepeatEvent) _input.key(code, event is KeyDownEvent);
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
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
                  : LayoutBuilder(
                      builder: (context, constraints) {
                        _viewport = constraints.biggest;
                        return _Surface(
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
                            if (!_active || _normalise(e.localPosition) == null) {
                              return;
                            }
                            _sendMouseMove(e.localPosition);
                            _input.wheel(e.scrollDelta.dx, e.scrollDelta.dy);
                          },
                        );
                      },
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The interactive picture surface: pointer capture plus key forwarding.
class _Surface extends StatelessWidget {
  const _Surface({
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
            child: FittedBox(
              fit: BoxFit.contain,
              child: SizedBox(
                width: image.width.toDouble(),
                height: image.height.toDouble(),
                child: RawImage(image: image, fit: BoxFit.fill),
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
