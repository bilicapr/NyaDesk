import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/ipc/wire.dart';

void main() {
  group('IPC framing', () {
    test('encodes the little-endian header and kind byte', () {
      final frame = encodeFrame(IpcKind.control, [0x7B, 0x7D]);
      expect(frame.length, 7);
      expect(frame.sublist(0, 4), [3, 0, 0, 0]);
      expect(frame[4], IpcKind.control);
      expect(frame.sublist(5), [0x7B, 0x7D]);
    });

    test('decodes a control payload as JSON', () {
      final payload = '{"event":"session.state","data":{"state":"connected"}}'
          .codeUnits;
      final frame = IpcFrame(IpcKind.control, Uint8List.fromList(payload));
      final json = frame.asJson;
      expect(json, isNotNull);
      expect(json!['event'], 'session.state');
      expect((json['data'] as Map)['state'], 'connected');
    });

    test('non-control frames are not parsed as JSON', () {
      final frame = IpcFrame(IpcKind.video, Uint8List.fromList([0, 0, 0, 1]));
      expect(frame.asJson, isNull);
      expect(frame.isVideo, isTrue);
    });

    test('rejects malformed JSON without throwing', () {
      final frame =
          IpcFrame(IpcKind.control, Uint8List.fromList('not-json'.codeUnits));
      expect(frame.asJson, isNull);
    });
  });
}
