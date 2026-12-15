import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/app/app_state.dart';
import 'package:nyadesk_ui/desktop/app/theme.dart';
import 'package:nyadesk_ui/desktop/data/ui_settings.dart';
import 'package:nyadesk_ui/desktop/ipc/net_client.dart';
import 'package:nyadesk_ui/desktop/pages/settings_page.dart';

/// t-desktop-settings (t3): F-11, F-40 and F-41.
class _Daemon {
  final events = StreamController<DaemonEvent>.broadcast(sync: true);
  final closed = StreamController<Object>.broadcast(sync: true);
  final updates = <Map<String, dynamic>>[];
  final patches = <Map<String, dynamic>>[];
  bool failSettings = false;
  final info = <String, dynamic>{
    'server_connected': true,
    'server_url': 'wss://signal.example',
    'stun': ['stun:a.example:3478'],
    'resolution': 'auto',
    'codec': 'h264',
    'fps': 60,
    'bitrate_kbps': 8000,
    'pairing_mode': 'temporary',
    'allow_connections': true,
    'allow_control': true,
    'allow_insecure_http': false,
    'prefer_physical_udp': true,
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
        final patch = Map<String, dynamic>.from(params);
        updates.add(patch);
        if (failSettings) {
          throw const DaemonFault(
            'NOT_SUPPORTED',
            'could not save settings',
            'settings.update',
          );
        }
        patches.add(patch);
        info.addAll(patch);
        return <String, dynamic>{};
      }
      return <String, dynamic>{};
    },
  );
}

class _MemoryStore extends UiSettingsStore {
  _MemoryStore() : super(path: 'C:/nonexistent/ui-settings-test.json');
  UiSettings? saved;

  @override
  Future<UiSettings> load() async => saved ?? const UiSettings();

  @override
  Future<void> save(UiSettings settings) async {
    saved = settings;
  }
}

Future<(AppController, DesktopPreferences, _MemoryStore)> _pump(
  WidgetTester tester,
  _Daemon daemon,
) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1440, 1200);
  addTearDown(tester.view.reset);
  final controller = AppController.forTesting(daemon.connect);
  await controller.start();
  final store = _MemoryStore();
  final prefs = await DesktopPreferences.load(store);
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: NyaTheme.build(),
      home: Scaffold(
        body: SettingsPage(controller: controller, prefs: prefs),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (controller, prefs, store);
}

Future<void> _dispose(
  WidgetTester tester,
  AppController controller,
  DesktopPreferences prefs,
) async {
  await tester.pumpWidget(const SizedBox());
  controller.dispose();
  prefs.dispose();
  await tester.pump(const Duration(seconds: 6));
}

void main() {
  testWidgets('F-11: decorative switches are removed; allow_connections is daemon-owned', (
    tester,
  ) async {
    final daemon = _Daemon();
    final (controller, prefs, store) = await _pump(tester, daemon);
    try {
      // 常规: only the real local preferences remain, no decorative switches.
      expect(find.text('关闭窗口时'), findsOneWidget);
      expect(find.byType(Switch), findsNothing);
      for (final removed in [
        '开机自动启动',
        '防止电脑休眠',
        '远程协助剪贴板识别',
        '截图与文件存储路径',
      ]) {
        expect(find.text(removed), findsNothing, reason: removed);
      }

      await tester.tap(find.text('安全'));
      await tester.pumpAndSettle();
      expect(find.text('客户端锁定'), findsNothing);
      // allow_connections, allow_control, allow_insecure_http only.
      expect(find.byType(Switch), findsNWidgets(3));

      await tester.tap(find.byType(Switch).first);
      await tester.pumpAndSettle();
      expect(daemon.patches.last, {'allow_connections': false});
      expect(controller.deviceInfo['allow_connections'], isFalse);
      // It went to the daemon, not to a UI-only mirror.
      expect(store.saved, isNull);
      expect(tester.widget<Switch>(find.byType(Switch).first).value, isFalse);
    } finally {
      await _dispose(tester, controller, prefs);
    }
  });

  testWidgets('F-41: leaving the page flushes a debounced signalling server edit', (
    tester,
  ) async {
    final daemon = _Daemon();
    final (controller, prefs, _) = await _pump(tester, daemon);
    try {
      await tester.tap(find.text('网络'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNWidgets(2));
      await tester.enterText(find.byType(TextField).first, 'wss://edge.example');
      await tester.pump();
      // Still inside the 700 ms debounce: nothing sent yet.
      expect(daemon.updates, isEmpty);

      // The page goes away before the debounce fires.
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(daemon.updates, hasLength(1));
      expect(daemon.updates.last['server_url'], 'wss://edge.example');
      expect(daemon.updates.last['stun'], ['stun:a.example:3478']);
      expect(daemon.patches, hasLength(1));
    } finally {
      controller.dispose();
      prefs.dispose();
      await tester.pump(const Duration(seconds: 6));
    }
  });

  testWidgets('F-41: debounce coalesces typing and submit sends immediately', (
    tester,
  ) async {
    final daemon = _Daemon();
    final (controller, prefs, _) = await _pump(tester, daemon);
    try {
      await tester.tap(find.text('网络'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, 'wss://first.example');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.enterText(find.byType(TextField).first, 'wss://last.example');
      await tester.pump(const Duration(milliseconds: 300));
      expect(daemon.updates, isEmpty);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(daemon.updates, hasLength(1));
      expect(daemon.updates.single['server_url'], 'wss://last.example');

      // Enter in the STUN field commits now instead of waiting 700 ms.
      await tester.enterText(
        find.byType(TextField).at(1),
        'stun:x.example:3478\nstun:y.example:3478',
      );
      await tester.pump();
      expect(daemon.updates, hasLength(1));
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(daemon.updates, hasLength(2));
      expect(daemon.updates.last['stun'], [
        'stun:x.example:3478',
        'stun:y.example:3478',
      ]);
    } finally {
      await _dispose(tester, controller, prefs);
    }
  });

  testWidgets('F-41: a failed final flush is reported without an unhandled error', (
    tester,
  ) async {
    final daemon = _Daemon()..failSettings = true;
    final (controller, prefs, _) = await _pump(tester, daemon);
    try {
      await tester.tap(find.text('网络'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byType(TextField).first,
        'wss://unwritable.example',
      );
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      expect(daemon.updates.last['server_url'], 'wss://unwritable.example');
      expect(daemon.patches, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      controller.dispose();
      prefs.dispose();
      await tester.pump(const Duration(seconds: 6));
    }
  });

  test('F-40: a stats tick notifies only statsListenable', () async {
    final daemon = _Daemon();
    final controller = AppController.forTesting(daemon.connect);
    await controller.start();
    daemon.events.add(
      const DaemonEvent('session.state', {
        'session_id': 's1',
        'state': 'connected',
        'role': 'ui',
      }),
    );
    var global = 0;
    var stats = 0;
    Map<String, dynamic>? seen;
    controller.addListener(() => global++);
    controller.statsListenable.addListener(() {
      stats++;
      seen = controller.lastStats;
    });
    await Future<void>.delayed(Duration.zero);

    daemon.events.add(
      const DaemonEvent('session.stats', {'session_id': 's1', 'rtt_ms': 37}),
    );
    await Future<void>.delayed(Duration.zero);
    expect(global, 0, reason: 'stats must not rebuild the whole shell');
    expect(stats, 1);
    expect(seen?['rtt_ms'], 37);
    expect(controller.lastStats['rtt_ms'], 37);

    // Stats for another session are ignored by both listeners.
    daemon.events.add(
      const DaemonEvent('session.stats', {'session_id': 'other', 'rtt_ms': 1}),
    );
    await Future<void>.delayed(Duration.zero);
    expect(stats, 1);
    expect(controller.lastStats['rtt_ms'], 37);

    // A permission change is still a global notification.
    daemon.events.add(
      const DaemonEvent('session.permission', {
        'session_id': 's1',
        'view': true,
        'control': false,
      }),
    );
    await Future<void>.delayed(Duration.zero);
    expect(global, 1);
    expect(controller.controlAllowed, isFalse);
    controller.dispose();
  });
}
