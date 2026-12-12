import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app/app_state.dart';
import '../app/theme.dart';
import '../ipc/wire.dart';
import '../media/core.dart';
import '../media/hid.dart';

/// Remote desktop surface: decodes daemon video packets through the Rust core,
/// paints them letterboxed, and forwards HID input back to the session.
class SessionPage extends StatefulWidget {
  const SessionPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<SessionPage> createState() => _SessionPageState();
}

class _SessionPageState extends State<SessionPage> {
  final FocusNode _focus = FocusNode(debugLabel: 'remote-surface');

  StreamSubscription<Uint8List>? _video;
  VideoDecoder? _decoder;
  ui.Image? _image;
  String? _error;
  int _decoded = 0;
  bool _hardware = false;
  Stream<Uint8List>? _attachedTo;

  /// Size of the viewport the picture is fitted into, in logical pixels.
  Size _viewport = Size.zero;

  /// Source size of the current frame, used for cursor normalisation.
  Size _source = Size.zero;

  /// Cursor position the host last reported, in normalised coordinates.
  Offset _cursor = const Offset(0.5, 0.5);

  @override
  void initState() {
    super.initState();
    _syncStream();
  }

  /// Re-subscribes only when the controller hands over a different stream
  /// (daemon reconnect), so rebuilds never duplicate the video listener.
  void _syncStream() {
    final stream = widget.controller.videoFrames;
    if (identical(stream, _attachedTo)) return;
    _attachedTo = stream;
    _video?.cancel();
    _video = null;
    if (stream == null) return;
    _decoder ??= NyadeskCore.instance.createDecoder();
    _hardware = _decoder!.isHardware;
    _video = stream.listen(_onPacket, onError: (Object error) {
      if (mounted) setState(() => _error = '$error');
    });
  }

  /// Strips the 30-byte protocol header before handing the access unit to the
  /// decoder: the Annex-B parser would otherwise treat the header as payload.
  void _onPacket(Uint8List payload) {
    final decoder = _decoder;
    if (decoder == null) return;
    final frame = VideoFrame.parse(payload);
    if (frame == null) return;
    if (frame.isKeyframe) decoder.flush();
    final decoded = decoder.decode(frame.nal);
    if (decoded == null) return;
    _decoded = decoder.frames;
    _source = Size(decoded.width.toDouble(), decoded.height.toDouble());
    ui.decodeImageFromPixels(
      decoded.rgba,
      decoded.width,
      decoded.height,
      ui.PixelFormat.rgba8888,
      (image) {
        if (!mounted) {
          image.dispose();
          return;
        }
        final old = _image;
        setState(() {
          _image = image;
          _error = null;
        });
        old?.dispose();
      },
    );
  }

  /// Rectangle the picture actually occupies inside the viewport.
  Rect get _imageRect {
    if (_viewport.isEmpty || _source.isEmpty) return Rect.zero;
    final scale =
        math.min(_viewport.width / _source.width, _viewport.height / _source.height);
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
    if (!widget.controller.sessionConnected) return;
    final point = _normalise(local);
    if (point == null || point == _cursor) return;
    _cursor = point;
    unawaited(widget.controller.sendInput({
      'kind': 'mouse_move',
      'x': double.parse(point.dx.toStringAsFixed(5)),
      'y': double.parse(point.dy.toStringAsFixed(5)),
      'screen': 0,
    }));
  }

  void _sendButton(PointerEvent event, bool down) {
    if (!widget.controller.sessionConnected) return;
    final button = switch (event.buttons) {
      kSecondaryMouseButton => 2,
      kMiddleMouseButton => 3,
      _ => 1,
    };
    unawaited(widget.controller.sendInput({
      'kind': 'mouse_button',
      'button': button,
      'down': down,
    }));
  }

  void _sendWheel(PointerScrollEvent event) {
    if (!widget.controller.sessionConnected) return;
    final dy = -event.scrollDelta.dy / 120;
    final dx = -event.scrollDelta.dx / 120;
    if (dy.round() == 0 && dx.round() == 0) return;
    unawaited(widget.controller.sendInput({
      'kind': 'wheel',
      'dx': dx.round(),
      'dy': dy.round(),
    }));
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!widget.controller.sessionConnected) return KeyEventResult.ignored;
    if (event is! KeyDownEvent && event is! KeyUpEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final code = Hid.forKey(event.logicalKey);
    if (code == 0) return KeyEventResult.ignored;
    final down = event is! KeyUpEvent;
    // Auto-repeat is delivered as KeyRepeatEvent; the host repeats on its own.
    if (event is KeyRepeatEvent) return KeyEventResult.handled;
    unawaited(widget.controller.sendInput({
      'kind': 'key',
      'code': code,
      'down': down,
    }));
    return KeyEventResult.handled;
  }

  /// Returns the keyboard to the host after focus moves away so no key sticks.
  void _releaseKeys() {
    if (!widget.controller.sessionConnected) return;
    final keys = HardwareKeyboard.instance.logicalKeysPressed;
    for (final key in keys) {
      final code = Hid.forKey(key);
      if (code == 0) continue;
      unawaited(widget.controller.sendInput({
        'kind': 'key',
        'code': code,
        'down': false,
      }));
    }
  }

  @override
  void dispose() {
    _video?.cancel();
    _decoder?.dispose();
    _image?.dispose();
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
            onHangUp: controller.hangUp,
          ),
          const SizedBox(height: 14),
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: const Color(0xFF04070D),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: NyaColors.border),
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
                          onEnter: () => _focus.requestFocus(),
                          onExit: _releaseKeys,
                          onDown: (event) => _sendButton(event, true),
                          onUp: (event) => _sendButton(event, false),
                          onScroll: _sendWheel,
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
    required this.onEnter,
    required this.onExit,
    required this.onDown,
    required this.onUp,
    required this.onScroll,
  });

  final ui.Image image;
  final FocusNode focus;
  final KeyEventResult Function(FocusNode, KeyEvent) onKey;
  final void Function(Offset) onMove;
  final VoidCallback onEnter;
  final VoidCallback onExit;
  final void Function(PointerDownEvent) onDown;
  final void Function(PointerUpEvent) onUp;
  final void Function(PointerScrollEvent) onScroll;

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: focus,
      onKeyEvent: onKey,
      child: MouseRegion(
        onEnter: (_) {
          onEnter();
          focus.requestFocus();
        },
        onExit: (_) => onExit(),
        onHover: (event) => onMove(event.localPosition),
        cursor: SystemMouseCursors.precise,
        child: Listener(
          onPointerDown: onDown,
          onPointerUp: onUp,
          onPointerMove: (event) => onMove(event.localPosition),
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
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 72,
            height: 72,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: NyaColors.surfaceRaised,
              border: Border.all(color: NyaColors.borderStrong),
            ),
            child: const Icon(Icons.desktop_windows_rounded,
                size: 30, color: NyaColors.textMuted),
          ),
          const SizedBox(height: 18),
          Text('还没有远程画面', style: NyaText.title),
          const SizedBox(height: 8),
          Text(
            error ?? '在「远程协助」页输入对方设备 ID 发起连接，连接建立后画面会显示在这里。',
            textAlign: TextAlign.center,
            style: NyaText.body.copyWith(
                color: error == null ? NyaColors.textMuted : NyaColors.danger),
          ),
          const SizedBox(height: 18),
          StatusChip(
            label: _stateLabel(controller),
            color: NyaColors.textMuted,
          ),
        ],
      ),
    );
  }

  static String _stateLabel(AppController controller) {
    final state = controller.sessionState['state'];
    return state == null ? '等待会话' : '会话状态：$state';
  }
}

class _SessionBar extends StatelessWidget {
  const _SessionBar({
    required this.controller,
    required this.decoded,
    required this.hardware,
    required this.onHangUp,
  });

  final AppController controller;
  final int decoded;
  final bool hardware;
  final Future<void> Function() onHangUp;

  @override
  Widget build(BuildContext context) {
    final state = '${controller.sessionState['state'] ?? 'idle'}';
    final connected = controller.sessionConnected;
    final stats = controller.lastStats;
    final fps = stats['fps'] ?? stats['render_fps'];
    final bitrate = stats['bitrate_kbps'];
    final latency = stats['rtt_ms'] ?? stats['latency_ms'];
    return Panel(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      child: Row(
        children: [
          StatusChip(
            label: connected ? '已连接' : state,
            color: connected ? NyaColors.accent : NyaColors.textMuted,
            pulse: connected,
          ),
          const SizedBox(width: 16),
          _Metric(label: '解码', value: '$decoded'),
          _Metric(label: 'FPS', value: fps == null ? '—' : '$fps'),
          _Metric(label: '码率', value: bitrate == null ? '—' : '${bitrate}kbps'),
          _Metric(label: '延迟', value: latency == null ? '—' : '${latency}ms'),
          _Metric(label: '解码器', value: hardware ? '硬件' : '软件'),
          const Spacer(),
          GhostButton(
            label: '断开',
            icon: Icons.call_end_rounded,
            tone: NyaColors.danger,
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
          Text(label, style: NyaText.label.copyWith(fontSize: 10.5)),
          const SizedBox(height: 3),
          Text(value,
              style: NyaText.body.copyWith(
                  color: NyaColors.text, fontWeight: FontWeight.w600)),
        ],
      ),
    );
  }
}
