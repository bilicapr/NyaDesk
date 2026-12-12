import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../app/app_state.dart';
import '../app/theme.dart';
import '../media/core.dart';

/// Remote desktop surface: feeds daemon video frames through the Rust decoder
/// and paints the resulting RGBA image into a letterboxed viewport.
class SessionPage extends StatefulWidget {
  const SessionPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<SessionPage> createState() => _SessionPageState();
}

class _SessionPageState extends State<SessionPage> {
  StreamSubscription<Uint8List>? _video;
  VideoDecoder? _decoder;
  ui.Image? _image;
  String? _error;
  int _decoded = 0;
  bool _hardware = false;
  Stream<Uint8List>? _attachedTo;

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

  void _onPacket(Uint8List packet) {
    final decoder = _decoder;
    if (decoder == null) return;
    final frame = decoder.decode(packet);
    if (frame == null) return;
    _decoded = decoder.frames;
    ui.decodeImageFromPixels(
      frame.rgba,
      frame.width,
      frame.height,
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

  @override
  void dispose() {
    _video?.cancel();
    _decoder?.dispose();
    _image?.dispose();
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
                  : _Stage(image: _image!),
            ),
          ),
        ],
      ),
    );
  }
}

class _Stage extends StatelessWidget {
  const _Stage({required this.image});

  final ui.Image image;

  @override
  Widget build(BuildContext context) {
    return SizedBox.expand(
      child: FittedBox(
        fit: BoxFit.contain,
        child: SizedBox(
          width: image.width.toDouble(),
          height: image.height.toDouble(),
          child: RawImage(image: image, fit: BoxFit.fill),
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
            error ?? '在「协助」页输入对方设备 ID 发起连接，连接建立后画面会显示在这里。',
            textAlign: TextAlign.center,
            style: NyaText.body.copyWith(
                color: error == null ? NyaColors.textMuted : NyaColors.danger),
          ),
          const SizedBox(height: 18),
          StatusChip(
            label: _hardwareLabel(controller),
            color: NyaColors.textMuted,
          ),
        ],
      ),
    );
  }

  static String _hardwareLabel(AppController controller) {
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
    final state = '${controller.sessionState['state'] ?? '空闲'}';
    final stats = controller.lastStats;
    final fps = stats['fps'] ?? stats['render_fps'];
    final bitrate = stats['bitrate_kbps'];
    final latency = stats['rtt_ms'] ?? stats['latency_ms'];
    return Panel(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      child: Row(
        children: [
          StatusChip(
            label: state,
            color: state == '空闲' ? NyaColors.textMuted : NyaColors.accent,
            pulse: state != '空闲',
          ),
          const SizedBox(width: 16),
          _Metric(label: '解码', value: '$decoded'),
          _Metric(label: 'FPS', value: fps == null ? '—' : '$fps'),
          _Metric(
              label: '码率',
              value: bitrate == null ? '—' : '${bitrate}kbps'),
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
