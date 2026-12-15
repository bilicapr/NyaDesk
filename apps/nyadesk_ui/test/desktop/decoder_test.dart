import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/media/core.dart';

/// These tests drive the real cdylib rather than a stub, so they prove the FFI
/// struct layout and the YUV to RGBA conversion agree with what the Rust side
/// produces. A missing fixture, library or dependency is a failure, never a
/// skipped test: the pipeline depends on this path actually working.

/// Finds the `apps/nyadesk_ui` directory from the test process working directory.
Directory _uiRoot() {
  var directory = Directory.current.absolute;
  for (var depth = 0; depth < 12; depth += 1) {
    for (final candidate in [
      directory,
      Directory(
        '${directory.path}${Platform.pathSeparator}apps${Platform.pathSeparator}nyadesk_ui',
      ),
    ]) {
      final fixture = File(
        '${candidate.path}${Platform.pathSeparator}test${Platform.pathSeparator}desktop${Platform.pathSeparator}fixtures${Platform.pathSeparator}big_frame.h264',
      );
      if (fixture.existsSync()) return candidate;
    }
    final parent = directory.parent;
    if (parent.path == directory.path) break;
    directory = parent;
  }
  fail(
    'cannot locate apps/nyadesk_ui/test/desktop/fixtures from ${Directory.current.path}',
  );
}

String _join(List<String> parts) => parts.join(Platform.pathSeparator);

// The cdylib links FFmpeg dynamically but falls back to its built-in decoder.
// Adding the library's own directory to the DLL search path makes the sibling
// FFmpeg DLLs resolvable without requiring the caller to edit PATH.
void _addDllSearchDirectory(String directory) {
  if (!Platform.isWindows) return;
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final setDllDirectory = kernel32
      .lookupFunction<
        Int32 Function(Pointer<Utf16>),
        int Function(Pointer<Utf16>)
      >('SetDllDirectoryW');
  final path = directory.toNativeUtf16();
  try {
    final ok = setDllDirectory(path);
    expect(ok, isNot(0), reason: 'SetDllDirectoryW failed for $directory');
  } finally {
    malloc.free(path);
  }
}

void main() {
  final uiRoot = _uiRoot();
  final repoRoot = uiRoot.parent.parent.path;
  final libraryName = Platform.isWindows
      ? 'nyadesk_core.dll'
      : 'libnyadesk_core.so';
  final override = Platform.environment['NYADESK_CORE_DLL'];
  final candidates = <String>[
    if (override != null && override.isNotEmpty) override,
    _join([repoRoot, 'apps', 'desktop', 'dist', 'NyaDesk', libraryName]),
    _join([repoRoot, 'apps', 'core', 'target', 'release', libraryName]),
  ];
  final dll = candidates
      .map(File.new)
      .where((file) => file.existsSync())
      .firstOrNull;

  final cases = <String, List<int>>{
    // 640x360 goes through swscale, 96x96 through the banded converter.
    'big_frame.h264': [640, 360],
    'mid_frame.h264': [96, 96],
  };

  for (final entry in cases.entries) {
    test('${entry.key} decodes to a red RGBA frame through the cdylib', () {
      expect(
        dll,
        isNotNull,
        reason: 'core cdylib not built; looked in: ${candidates.join(', ')}',
      );
      final fixture = File(
        _join([uiRoot.path, 'test', 'desktop', 'fixtures', entry.key]),
      );
      expect(
        fixture.existsSync(),
        isTrue,
        reason: 'fixture missing: ${fixture.path}',
      );
      _addDllSearchDirectory(dll!.absolute.parent.path);
      final core = NyadeskCore.openFrom(dll.absolute.path);
      final decoder = core.createDecoder();
      try {
        final frame = decoder.decode(fixture.readAsBytesSync());
        expect(decoder.lastStatus, DecodeStatus.frame);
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
      } finally {
        decoder.dispose();
      }
    });
  }
}
