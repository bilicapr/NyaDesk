import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/app/app_state.dart';
import 'package:nyadesk_ui/desktop/app/theme.dart';
import 'package:nyadesk_ui/desktop/data/ui_settings.dart';
import 'package:nyadesk_ui/desktop/ipc/net_client.dart';
import 'package:nyadesk_ui/desktop/pages/settings_page.dart';

final class _MemoryUiStore extends UiSettingsStore {
  UiSettings saved = const UiSettings();

  @override
  Future<UiSettings> load() async => saved;

  @override
  Future<void> save(UiSettings settings) async => saved = settings;
}

final class _Daemon {
  final events = StreamController<DaemonEvent>.broadcast(sync: true);
  final closed = StreamController<Object>.broadcast(sync: true);
  final patches = <Map<String, dynamic>>[];
  bool failSettings = true;
  Map<String, dynamic> info = <String, dynamic>{
    'server_connected': true,
    'device_id': '123456789',
    'name': 'This PC',
    'server_url': 'https://signal.example',
    'stun': <String>[],
    'allow_connections': true,
    'allow_control': true,
    'pairing_mode': 'temporary',
    'fps': 60,
    'bitrate_kbps': 8000,
    'resolution': 'auto',
    'codec': 'h264',
  };

  Future<DaemonLink> connect() async => DaemonLink(
    helloResult: const {'server_connected': true},
    events: events.stream,
    closed: closed.stream,
    videoFrames: const Stream.empty(),
    sendInput: (_) async {},
    close: () async {},
    call: (method, params) async {
      if (method == 'device.info') return Map<String, dynamic>.from(info);
      if (method == 'settings.update') {
        if (failSettings) {
          throw const DaemonFault(
            'SIGNAL_REJECTED',
            'settings refused',
            'settings.update',
          );
        }
        final patch = Map<String, dynamic>.from(params);
        patches.add(patch);
        info.addAll(patch);
        return Map<String, dynamic>.from(info);
      }
      return <String, dynamic>{};
    },
  );
}

void main() {
  testWidgets('F-37 a refused settings write rolls the switch back and explains why', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1100, 1500);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final daemon = _Daemon();
    final controller = AppController.forTesting(daemon.connect);
    await controller.start();
    final prefs = await DesktopPreferences.load(_MemoryUiStore());
    addTearDown(prefs.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: NyaTheme.build(),
        home: Scaffold(body: SettingsPage(controller: controller, prefs: prefs)),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('Security'));
    await tester.pump();
    await tester.pump();

    // The first switch on the security tab is allow_connections.
    final switches = find.byType(Switch);
    expect(tester.widget<Switch>(switches.at(0)).value, isTrue);
    expect(tester.widget<Switch>(switches.at(1)).value, isTrue);

    await tester.ensureVisible(switches.at(0));
    await tester.tap(switches.at(0));
    await tester.pump();
    await tester.pump();
    expect(tester.widget<Switch>(switches.at(0)).value, isTrue, reason: 'rolled back to device.info');
    expect(find.textContaining('Settings not applied'), findsOneWidget);
    expect(daemon.patches, isEmpty);

    // A second refused write (allow_control) rolls back too.
    await tester.pump(const Duration(seconds: 5));
    await tester.ensureVisible(switches.at(1));
    await tester.tap(switches.at(1));
    await tester.pump();
    await tester.pump();
    expect(tester.widget<Switch>(switches.at(1)).value, isTrue);
    expect(find.textContaining('Settings not applied'), findsOneWidget);

    // With the daemon accepting writes the same controls persist.
    daemon.failSettings = false;
    await tester.pump(const Duration(seconds: 5));
    await tester.ensureVisible(switches.at(0));
    await tester.tap(switches.at(0));
    await tester.pump();
    await tester.pump();
    expect(tester.widget<Switch>(switches.at(0)).value, isFalse);
    expect(daemon.patches.last, <String, dynamic>{'allow_connections': false});
    expect(controller.deviceInfo['allow_connections'], isFalse);
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
    await tester.pump(const Duration(seconds: 6));
  });
}