import 'dart:async';
import 'dart:collection';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../ipc/wire.dart';
import 'core.dart';

/// Rates count received compressed payload (including locally dropped frames)
/// and actual presentations, not decoder output. Use real elapsed time since
/// timers can be delayed by scheduling or machine sleep.
final class VideoMeter {
  int _bytes = 0;
  int _presented = 0;

  void received(int bytes) => _bytes += bytes;
  void presented() => _presented++;

  ({int fps, int bitrateKbps}) sample(Duration interval) {
    final us = interval.inMicroseconds;
    if (us <= 0) throw ArgumentError.value(interval, 'interval');
    final rates = (
      fps: (_presented * Duration.microsecondsPerSecond / us).round(),
      bitrateKbps: (_bytes * 8000 / us).round(),
    );
    _bytes = _presented = 0;
    return rates;
  }
}

/// One instance per session/stream. [onFrame] assumes ownership of the image.
/// Call [markPresented] once after Flutter paints that specific image.
final class VideoPipeline {
  VideoPipeline({
    required this.onFrame,
    required this.onMetrics,
    required this.onError,
    this.onNeedKey,
    this.decoderFactory = _nativeDecoder,
  });

  final void Function(ui.Image image, int decoded, bool hardware) onFrame;
  final void Function(int fps, int bitrateKbps) onMetrics;
  final void Function(Object error) onError;

  /// Asks the host for an IDR frame. Called at startup for the first delta,
  /// at most once per [_keyRequestInterval], after a recoverable decode
  /// error, and when the pending queue overflowed. The host also throttles
  /// force_idr, so a second layer of backpressure is harmless.
  final void Function()? onNeedKey;
  // Must be isolate-sendable. The decoder itself never crosses an isolate.
  final VideoDecoder Function() decoderFactory;

  final _meter = VideoMeter();
  final _clock = Stopwatch();
  final _keyRequestClock = Stopwatch();
  static const _keyRequestInterval = Duration(seconds: 1);
  Timer? _timer;
  final _pending = Queue<VideoFrame>();
  final _stopped = Completer<void>();
  SendPort? _commands;
  bool _busy = false;
  bool _disposed = false;
  // A mid-stream attach starts on a delta frame: ask for an IDR immediately.
  bool _needKey = true;
  int _generation = 0;

  void add(Uint8List payload) {
    if (_disposed) return;
    final frame = VideoFrame.parse(payload);
    if (frame == null) return;
    if (_timer == null) {
      _clock.start();
      _timer = Timer.periodic(const Duration(seconds: 1), _sample);
      unawaited(_start());
    }
    _meter.received(frame.nal.length);
    if (frame.screenChanged) {
      _generation++;
      _pending.clear();
      _needKey = true;
    }
    // Preserve a contiguous prefix of dependent frames. Once a delta is
    // dropped, resume only at a random access point, not the newest delta.
    if (frame.isKeyframe) {
      _needKey = false;
      _pending.clear();
    } else if (_needKey || _pending.length >= 4) {
      _requestKeyframe();
      return;
    }
    _pending.add(frame);
    _pump();
  }

  /// Marks the stream as waiting for a random access point and asks the host
  /// for an IDR, throttled so a burst of deltas produces a single request per
  /// interval. With [dropPending] it also discards queued frames whose
  /// reference chain is already broken.
  void _requestKeyframe({bool dropPending = false}) {
    if (_disposed) return;
    // On queue overflow the queued prefix is still contiguous behind the
    // frame being decoded, so it is kept and drained; only a broken reference
    // chain (decode error) makes those frames useless.
    if (dropPending) _pending.clear();
    _needKey = true;
    if (_keyRequestClock.isRunning &&
        _keyRequestClock.elapsed < _keyRequestInterval) {
      return;
    }
    _keyRequestClock
      ..reset()
      ..start();
    onNeedKey?.call();
  }

  void markPresented() {
    if (!_disposed) _meter.presented();
  }

  void _sample(Timer _) {
    final interval = _clock.elapsed;
    if (interval == Duration.zero || _disposed) return;
    _clock.reset();
    final rates = _meter.sample(interval);
    onMetrics(rates.fps, rates.bitrateKbps);
  }

  Future<void> _start() async {
    final replies = ReceivePort();
    replies.listen((message) {
      if (message == null) {
        replies.close();
        _stopped.complete();
        if (!_disposed) _fail(StateError('Video decoder stopped'));
      } else if (message is SendPort) {
        _commands = message;
        if (_disposed) {
          message.send(null);
        } else {
          _pump();
        }
      } else if (!_disposed) {
        if (message is _Result) {
          unawaited(_consume(message));
        } else {
          _fail(StateError(message.toString()));
        }
      }
    });
    try {
      await Isolate.spawn(
        _worker,
        (replies.sendPort, decoderFactory),
        debugName: 'nyadesk-video-decoder',
        onExit: replies.sendPort,
        onError: replies.sendPort,
      );
    } catch (error) {
      replies.close();
      _stopped.complete();
      if (!_disposed) _fail(error);
    }
  }

  void _fail(Object error) {
    unawaited(dispose());
    onError(error);
  }

  // Keep just one request in flight through decode AND image creation.
  void _pump() {
    final commands = _commands;
    if (_disposed || _busy || commands == null || _pending.isEmpty) return;
    _busy = true;
    final frame = _pending.removeFirst();
    commands.send((
      _generation,
      frame.isKeyframe,
      TransferableTypedData.fromList([frame.nal]),
    ));
  }

  Future<void> _consume(_Result result) async {
    final (generation, pixels, status) = result;
    try {
      if (generation != _generation) return;
      if (status == DecodeStatus.needKey || status == DecodeStatus.error) {
        // rc 2 (missing reference/corruption) or a decoder error: the
        // reference chain is broken, so retain the decoder but drop deltas
        // until a keyframe arrives and ask the host to send one now.
        _requestKeyframe(dropPending: true);
        return;
      }
      if (pixels == null) return;
      final (data, width, height, decoded, hardware) = pixels;
      final image = await _makeImage(
        data.materialize().asUint8List(),
        width,
        height,
      );
      if (_disposed || generation != _generation) {
        image.dispose();
      } else {
        onFrame(image, decoded, hardware);
      }
    } catch (error) {
      if (!_disposed && generation == _generation) onError(error);
    } finally {
      _busy = false;
      _pump();
    }
  }

  /// Invalidate callbacks immediately, even during isolate startup. The worker
  /// exits cooperatively so its finally block can destroy the native handle.
  Future<void> dispose() {
    if (!_disposed) {
      _disposed = true;
      _pending.clear();
      _clock.stop();
      _keyRequestClock.stop();
      if (_timer == null) _stopped.complete();
      _timer?.cancel();
      _commands?.send(null);
    }
    return _stopped.future;
  }
}

typedef _Request = (int, bool, TransferableTypedData);
typedef _Pixels = (TransferableTypedData, int, int, int, bool);
typedef _Result = (int, _Pixels?, DecodeStatus);

VideoDecoder _nativeDecoder() => NyadeskCore.instance.createDecoder();

Future<void> _worker((SendPort, VideoDecoder Function()) args) async {
  final (reply, createDecoder) = args;
  final commands = ReceivePort();
  VideoDecoder? decoder;
  try {
    decoder = createDecoder();
    reply.send(commands.sendPort);
    await for (final message in commands) {
      if (message == null) break;
      final (generation, key, data) = message as _Request;
      if (key) decoder.flush();
      final frame = decoder.decode(data.materialize().asUint8List());
      final pixels = frame == null
          ? null
          : (
              TransferableTypedData.fromList([frame.rgba]),
              frame.width,
              frame.height,
              decoder.frames,
              decoder.isHardware,
            );
      reply.send((generation, pixels, decoder.lastStatus));
    }
  } catch (error) {
    reply.send(error.toString());
  } finally {
    commands.close();
    decoder?.dispose();
  }
}

Future<ui.Image> _makeImage(Uint8List rgba, int width, int height) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(rgba);
  try {
    final descriptor = ui.ImageDescriptor.raw(
      buffer,
      width: width,
      height: height,
      pixelFormat: ui.PixelFormat.rgba8888,
    );
    try {
      final codec = await descriptor.instantiateCodec();
      try {
        return (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
    } finally {
      descriptor.dispose();
    }
  } finally {
    buffer.dispose();
  }
}
