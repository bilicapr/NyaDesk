import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/media/core.dart';

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('nyadesk-core-path-');
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  String writeFile(String relative) {
    final file = File('${root.path}${Platform.pathSeparator}$relative');
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(const [0]);
    return file.path;
  }

  group('resolveCoreLibraryPath on Windows', () {
    test('finds nyadesk_core.dll beside the executable', () {
      final exe = '${root.path}\\app\\nyadesk_ui.exe';
      final dll = writeFile('app\\nyadesk_core.dll');
      expect(
        resolveCoreLibraryPath(
          environment: const {},
          executable: exe,
          windows: true,
        ),
        dll,
      );
    });

    test('prefers an existing NYADESK_CORE_DLL override', () {
      final exe = '${root.path}\\app\\nyadesk_ui.exe';
      writeFile('app\\nyadesk_core.dll');
      final override = writeFile('custom\\my_core.dll');
      expect(
        resolveCoreLibraryPath(
          environment: {'NYADESK_CORE_DLL': override},
          executable: exe,
          windows: true,
        ),
        override,
      );
    });

    test('ignores a missing override and falls back beside the executable', () {
      final exe = '${root.path}\\app\\nyadesk_ui.exe';
      final dll = writeFile('app\\nyadesk_core.dll');
      expect(
        resolveCoreLibraryPath(
          environment: {'NYADESK_CORE_DLL': '${root.path}\\missing\\nope.dll'},
          executable: exe,
          windows: true,
        ),
        dll,
      );
    });

    test('falls back to the bare soname, never a build-machine path', () {
      final exe = '${root.path}\\app\\nyadesk_ui.exe';
      final resolved = resolveCoreLibraryPath(
        environment: const {},
        executable: exe,
        windows: true,
      );
      expect(resolved, 'nyadesk_core.dll');
      expect(resolved, isNot(contains(root.path)));
    });
  });

  group('resolveCoreLibraryPath on Unix layouts', () {
    test('finds libnyadesk_core.so beside the executable', () {
      final exe = '${root.path}/app/nyadesk_ui';
      writeFile('app/libnyadesk_core.so');
      final resolved = resolveCoreLibraryPath(
        environment: const {},
        executable: exe,
        windows: false,
      );
      expect(resolved, endsWith('app/libnyadesk_core.so'));
      expect(File(resolved).existsSync(), isTrue);
    });

    test('finds libnyadesk_core.dylib beside the executable', () {
      final exe = '${root.path}/app/nyadesk_ui';
      writeFile('app/libnyadesk_core.dylib');
      final resolved = resolveCoreLibraryPath(
        environment: const {},
        executable: exe,
        windows: false,
      );
      expect(resolved, endsWith('app/libnyadesk_core.dylib'));
      expect(File(resolved).existsSync(), isTrue);
    });

    test('finds the macOS framework-relative dylib', () {
      final exe = '${root.path}/Contents/MacOS/nyadesk_ui';
      writeFile('Contents/Frameworks/libnyadesk_core.dylib');
      final resolved = resolveCoreLibraryPath(
        environment: const {},
        executable: exe,
        windows: false,
      );
      expect(
        resolved,
        endsWith('Contents/MacOS/../Frameworks/libnyadesk_core.dylib'),
      );
      expect(File(resolved).existsSync(), isTrue);
    });

    test('falls back to the bare soname when no library exists', () {
      final exe = '${root.path}/app/nyadesk_ui';
      final resolved = resolveCoreLibraryPath(
        environment: const {},
        executable: exe,
        windows: false,
      );
      expect(resolved, 'libnyadesk_core.so');
      expect(resolved, isNot(contains(root.path)));
    });
  });
}
