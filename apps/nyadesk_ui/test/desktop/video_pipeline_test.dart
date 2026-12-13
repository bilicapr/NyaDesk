import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/ipc/wire.dart';
import 'package:nyadesk_ui/desktop/media/core.dart';
import 'package:nyadesk_ui/desktop/media/video_pipeline.dart';

Uint8List _packet(int id, {int flags = 0}) =>
    Uint8List(VideoFrame.headerSize + 1)
      ..[16] = flags
      ..last = id;

// Only a SendPort crosses into the real decoder isolate.
VideoDecoder Function() _factory(SendPort log) =>
    () => _Decoder(log);

class _Decoder implements VideoDecoder {
  _Decoder(this.log) {
    log.send(Isolate.current.debugName);
  }
  final SendPort log;
  @override
  int frames = 0;
  @override
  bool get isHardware => false;
  @override
  void flush() => log.send('flush');
  @override
  void dispose() => log.send('dispose');
  @override
  DecodedVideoFrame? decode(Uint8List nal) {
    log.send(nal.single);
    if (nal.single == 0) return null;
    frames++;
    return DecodedVideoFrame(
      rgba: Uint8List(4),
      width: 1,
      height: 1,
      ptsUs: frames,
    );
  }
}

VideoDecoder _failedDecoder() => throw StateError('decoder unavailable');

void main() {
  test('rates use elapsed time, received bytes and only painted frames', () {
    final meter = VideoMeter()
      ..received(100000)
      ..received(25000);
    for (var i = 0; i < 45; i++) {
      meter.presented();
    }
    expect(meter.sample(const Duration(milliseconds: 1500)), (
      fps: 30,
      bitrateKbps: 667,
    ));
    expect(meter.sample(const Duration(seconds: 1)), (fps: 0, bitrateKbps: 0));
    meter.received(125000);
    expect(meter.sample(const Duration(seconds: 1)), (
      fps: 0,
      bitrateKbps: 1000,
    ));
  });

  test(
    'startup backlog is bounded; a keyframe resumes dependent decoding',
    () async {
      final port = ReceivePort();
      final messages = <Object?>[];
      final released = Completer<void>();
      port.listen((value) {
        messages.add(value);
        if (value == 'dispose') released.complete();
      });
      addTearDown(port.close);
      final results = <int>[];
      final done = Completer<void>();
      late final VideoPipeline pipeline;
      pipeline = VideoPipeline(
        decoderFactory: _factory(port.sendPort),
        onFrame: (image, decoded, hardware) {
          image.dispose();
          results.add(decoded);
          if (decoded == 3) {
            pipeline.add(_packet(100)); // skipped until next keyframe
            pipeline.add(_packet(101, flags: 1));
          }
          if (decoded == 4) done.complete();
        },
        onMetrics: (_, _) {},
        onError: done.completeError,
      );
      addTearDown(pipeline.dispose);
      // The worker cannot acknowledge before the first synchronous burst ends.
      pipeline.add(
        _packet(0, flags: 1),
      ); // null output must still release credit
      for (var i = 1; i < 100; i++) {
        pipeline.add(_packet(i));
      }
      await done.future.timeout(const Duration(seconds: 5));
      await pipeline.dispose();
      await released.future.timeout(const Duration(seconds: 5));
      expect(messages, [
        'nyadesk-video-decoder',
        'flush',
        0,
        1,
        2,
        3,
        'flush',
        101,
        'dispose',
      ]);
      expect(results, [1, 2, 3, 4]);
    },
  );

  test(
    'dispose during worker startup suppresses late callbacks and is idempotent',
    () async {
      final port = ReceivePort();
      addTearDown(port.close);
      final events = <Object?>[];
      final released = Completer<void>();
      port.listen((event) {
        events.add(event);
        if (event == 'dispose') released.complete();
      });
      final pipeline = VideoPipeline(
        decoderFactory: _factory(port.sendPort),
        onFrame: (image, _, _) {
          image.dispose();
          fail('stale frame');
        },
        onMetrics: (_, _) => fail('stale metrics'),
        onError: (error) => fail(error.toString()),
      );
      pipeline.add(_packet(1));
      final stop = pipeline.dispose();
      pipeline.add(_packet(2));
      await Future.wait([
        stop,
        pipeline.dispose(),
        released.future,
      ]).timeout(const Duration(seconds: 5));
      expect(events, ['nyadesk-video-decoder', 'dispose']);
    },
  );

  test('decoder startup failure reports once and shuts down', () async {
    final failed = Completer<Object>();
    final pipeline = VideoPipeline(
      decoderFactory: _failedDecoder,
      onFrame: (image, _, _) {
        image.dispose();
        fail('unexpected image');
      },
      onMetrics: (_, _) {},
      onError: failed.complete,
    );
    addTearDown(pipeline.dispose);
    pipeline.add(_packet(1));
    final error = await failed.future.timeout(const Duration(seconds: 5));
    expect(error.toString(), contains('decoder unavailable'));
    await pipeline.dispose().timeout(const Duration(seconds: 5));
  });
}
