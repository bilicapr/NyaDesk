import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/app/daemon_launcher.dart';

void main() {
  group('DaemonLauncher.daemonEnvironment', () {
    test('drops an inherited blanket peer-check opt-out', () {
      final launcher = DaemonLauncher(log: (_) {});
      final environment = launcher.daemonEnvironment(
        inherited: {
          'NYADESK_IPC_ALLOW_UNVERIFIED_PEERS': 'yes',
          'PATH': r'C:\Windows',
        },
        shellExecutable: r'C:\Apps\NyaDesk\nyadesk_ui.exe',
      );
      expect(
        environment.containsKey(DaemonLauncher.allowUnverifiedPeersVariable),
        isFalse,
      );
      expect(environment['PATH'], r'C:\Windows');
      expect(
        environment[DaemonLauncher.uiExecutableVariable],
        r'C:\Apps\NyaDesk\nyadesk_ui.exe',
      );
    });

    test('never sets the opt-out in any layout', () {
      final launcher = DaemonLauncher(log: (_) {});
      for (final shell in <String>[
        r'C:\repo\apps\nyadesk_ui\build\windows\x64\runner\Debug\nyadesk_ui.exe',
        r'C:\repo\apps\nyadesk_ui\build\windows\x64\runner\Release\nyadesk_ui.exe',
        r'C:\Program Files\NyaDesk\NyaDesk.exe',
        'relative/nyadesk_ui',
      ]) {
        final environment = launcher.daemonEnvironment(
          inherited: const {'KEEP': 'me'},
          shellExecutable: shell,
        );
        expect(
          environment.containsKey(DaemonLauncher.allowUnverifiedPeersVariable),
          isFalse,
          reason: shell,
        );
        expect(environment[DaemonLauncher.uiExecutableVariable], shell);
        expect(environment['KEEP'], 'me');
      }
    });

    test('defaults the UI variable to this executable and copies env', () {
      final launcher = DaemonLauncher(log: (_) {});
      final inherited = Map<String, String>.of(Platform.environment)
        ..[DaemonLauncher.allowUnverifiedPeersVariable] = '1'
        ..[DaemonLauncher.uiExecutableVariable] = r'C:\stale.exe';
      final environment = launcher.daemonEnvironment(inherited: inherited);
      expect(
        environment[DaemonLauncher.uiExecutableVariable],
        Platform.resolvedExecutable,
      );
      expect(
        environment.containsKey(DaemonLauncher.allowUnverifiedPeersVariable),
        isFalse,
      );
      // The caller's map is not mutated.
      expect(inherited[DaemonLauncher.allowUnverifiedPeersVariable], '1');
    });

    test('locate honours an existing executable override', () {
      final dir = Directory.systemTemp.createTempSync('nyadesk-launcher-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final exe = File('${dir.path}${Platform.pathSeparator}nyadesk-net.exe')
        ..writeAsStringSync('fake');
      final launcher = DaemonLauncher(
        log: (_) {},
        executableOverride: exe.path,
      );
      expect(launcher.locate(), exe.path);
      expect(launcher.isRunning, isFalse);
    });
  });
}
