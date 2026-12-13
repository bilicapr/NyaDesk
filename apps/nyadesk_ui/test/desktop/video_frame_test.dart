import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/media/hid.dart';
import 'package:nyadesk_ui/desktop/ipc/wire.dart';

/// Builds a media-pipe video payload with the documented 30-byte header.
Uint8List videoPayload({
  int sessionId = 7,
  int seq = 42,
  int flags = 0,
  int screen = 1,
  int width = 1920,
  int height = 1080,
  int ptsUs = 123456,
  List<int> nal = const [0, 0, 0, 1, 0x65, 0x88],
}) {
  final payload = Uint8List(VideoFrame.headerSize + nal.length);
  final view = ByteData.view(payload.buffer);
  view.setUint64(0, sessionId, Endian.little);
  view.setUint64(8, seq, Endian.little);
  view.setUint8(16, flags);
  view.setUint8(17, screen);
  view.setUint16(18, width, Endian.little);
  view.setUint16(20, height, Endian.little);
  view.setUint64(22, ptsUs, Endian.little);
  payload.setRange(VideoFrame.headerSize, payload.length, nal);
  return payload;
}

void main() {
  test('video header is parsed and the access unit stays header-free', () {
    final frame = VideoFrame.parse(videoPayload(flags: 0x01 | 0x02 | (2 << 3) | 0x20));
    expect(frame, isNotNull);
    expect(frame!.sessionId, 7);
    expect(frame.seq, 42);
    expect(frame.screen, 1);
    expect(frame.width, 1920);
    expect(frame.height, 1080);
    expect(frame.ptsUs, 123456);
    expect(frame.isKeyframe, isTrue);
    expect(frame.hasConfig, isTrue);
    expect(frame.codecId, 2, reason: 'bits 3..4 carry the codec hint');
    expect(frame.colorFlags, 1, reason: 'BT.709 without full range');
    expect(frame.nal, equals(<int>[0, 0, 0, 1, 0x65, 0x88]));
  });

  test('video header reads the full-range colour bit', () {
    final frame = VideoFrame.parse(videoPayload(flags: 0x40));
    expect(frame!.colorFlags, 2);
    expect(frame.isKeyframe, isFalse);
    expect(frame.codecId, 0);
  });

  test('payloads without an access unit are rejected', () {
    expect(VideoFrame.parse(Uint8List(VideoFrame.headerSize)), isNull);
    expect(VideoFrame.parse(videoPayload(nal: const [])), isNull);
    expect(VideoFrame.parse(Uint8List(4)), isNull);
  });

  test('HID table covers the printable keys and modifiers', () {
    expect(Hid.forKey(LogicalKeyboardKey.keyA), 0x04);
    expect(Hid.forKey(LogicalKeyboardKey.keyZ), 0x1D);
    expect(Hid.forKey(LogicalKeyboardKey.digit0), 0x27);
    expect(Hid.forKey(LogicalKeyboardKey.enter), 0x28);
    expect(Hid.forKey(LogicalKeyboardKey.space), 0x2C);
    expect(Hid.forKey(LogicalKeyboardKey.arrowUp), 0x52);
    expect(Hid.forKey(LogicalKeyboardKey.shiftLeft), Hid.modifierLeftShift);
    expect(Hid.forKey(LogicalKeyboardKey.controlRight), Hid.modifierRightControl);
    expect(Hid.forKey(LogicalKeyboardKey.f12), 0x45);
  });

  test('keys the host cannot inject map to zero', () {
    expect(Hid.forKey(LogicalKeyboardKey.browserBack), 0);
  });
}
