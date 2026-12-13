import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/media/core.dart';

/// These tests drive the real cdylib rather than a stub, so they prove the FFI
/// struct layout and the YUV to RGBA conversion agree with what the Rust side
/// produces. They skip when the binary cannot be loaded on the current host.
void main() {
  /// The cdylib links FFmpeg dynamically, so it only loads where the AV DLLs
  /// sit beside it; the packaged app directory is the reliable location.
  final bundled = File(
      'E:/Users/Administrator/Desktop/code/NyaDesk/apps/desktop/dist/NyaDesk/nyadesk_core.dll');
  final built = File(
      'E:/Users/Administrator/Desktop/code/NyaDesk/apps/core/target/release/nyadesk_core.dll');
  final override = Platform.environment['NYADESK_CORE_DLL'];
  final dll = override != null && File(override).existsSync()
      ? File(override)
      : (built.existsSync() ? built : bundled);

  final cases = <String, List<int>>{
    // 640x360 goes through swscale, 96x96 through the banded converter.
    'big_frame.h264': [640, 360],
    'mid_frame.h264': [96, 96],
  };

  for (final entry in cases.entries) {
    test('${entry.key} decodes to a red RGBA frame', () {
      final fixture = File('test/fixtures/${entry.key}');
      if (!fixture.existsSync()) {
        markTestSkipped('fixture missing: ${fixture.path}');
        return;
      }
      if (!dll.existsSync()) {
        markTestSkipped('core cdylib missing: ${dll.path}');
        return;
      }
      final searchPath =
          (Platform.environment['PATH'] ?? '').toLowerCase().replaceAll('/', r'\');
      final libraryDir = dll.parent.path.replaceAll('/', r'\');
      if (!searchPath.contains(libraryDir.toLowerCase())) {
        markTestSkipped(
            'add $libraryDir to PATH so the FFmpeg DLLs beside the cdylib resolve');
        return;
      }
      late NyadeskCore core;
      try {
        core = NyadeskCore.instance;
        core.createDecoder();
      } on Object catch (error) {
        markTestSkipped('core cdylib not loadable here: $error');
        return;
      }

      final decoder = core.createDecoder();
      final frame = decoder.decode(fixture.readAsBytesSync());
      expect(frame, isNotNull, reason: 'one IDR frame should decode');

      final [width, height] = entry.value;
      expect(frame!.width, width);
      expect(frame.height, height);
      expect(frame.rgba.length, width * height * 4);

      // The fixture is solid red; this catches a swapped R/B or a wrong U/V
      // plane, which used to come back as a green frame.
      final head = frame.rgba.sublist(0, 4);
      expect(head[3], 255, reason: 'alpha must be opaque');
      expect(head[0], greaterThan(200), reason: 'red channel: $head');
      expect(head[1], lessThan(40), reason: 'green channel: $head');
      expect(head[2], lessThan(40), reason: 'blue channel: $head');

      decoder.dispose();
    });
  }
}
