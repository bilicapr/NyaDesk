import 'package:nyadesk_ui/navigation.dart' show SidebarItem;
import 'package:nyadesk_ui/desktop/main.dart' show NyaDeskApp;
import 'package:nyadesk_ui/desktop/win/shell_window.dart';
import 'package:nyadesk_ui/nyadesk_ui.dart';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/app/app_state.dart';
import 'package:nyadesk_ui/desktop/app/theme.dart';
import 'package:nyadesk_ui/desktop/data/ui_settings.dart';
import 'package:nyadesk_ui/desktop/ipc/net_client.dart';
import 'package:nyadesk_ui/desktop/pages/settings_page.dart';

class _Daemon {
  final events = StreamController<DaemonEvent>.broadcast(sync: true);
  final closed = StreamController<Object>.broadcast(sync: true);
  final patches = <Map<String, dynamic>>[];
  final info = <String, dynamic>{
    'server_connected': true,
    'server_url': 'wss://signal.example',
    'stun': ['stun:a.example:3478'],
    'resolution': 'auto',
    'codec': 'h264',
    'fps': 60,
    'bitrate_kbps': 8000,
    'pairing_mode': 'temporary',
    'pairing_custom_code': 'aBc123',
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

Future<(_Daemon, AppController, _MemoryStore)> _pumpPage(
  WidgetTester tester, {
  bool emptyCode = false,
}) async {
  final daemon = _Daemon();
  if (emptyCode) daemon.info['pairing_custom_code'] = '';
  final controller = AppController.forTesting(daemon.connect);
  await controller.start();
  final store = _MemoryStore();
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: NyaTheme.build(),
      home: Scaffold(
        body: SettingsPage(
          controller: controller,
          prefs: await DesktopPreferences.load(store),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (daemon, controller, store);
}

Future<void> _pick(WidgetTester tester, String current, String next) async {
  await tester.tap(find.text(current).first);
  await tester.pumpAndSettle();
  await tester.tap(find.text(next).last);
  await tester.pumpAndSettle();
}

class _DelayedStore extends _MemoryStore {
  final gate = Completer<void>();
  final started = Completer<void>();
  int calls = 0;
  @override
  Future<void> save(UiSettings settings) async {
    if (++calls == 1) {
      started.complete();
      await gate.future;
      throw StateError('disk full');
    }
    await super.save(settings);
  }
}

void main() {
  testWidgets('app shell keeps the sidebar the interface shipped with', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 900);
    addTearDown(tester.view.reset);
    final controller = AppController.forTesting(_Daemon().connect);
    final prefs = await DesktopPreferences.load(_MemoryStore());
    try {
      await tester.pumpWidget(
        NyaDeskApp(
          controller: controller,
          window: const NoopShellWindow(),
          prefs: prefs,
        ),
      );
      await tester.pump();
      for (final id in ['assist', 'favorites', 'logs', 'settings']) {
        expect(find.byKey(ValueKey('nav-$id')), findsOneWidget);
      }
      // Sharing the interface must not grow the desktop navigation.
      expect(find.byType(SidebarItem), findsNWidgets(4));
      expect(find.byType(NavigationBar), findsNothing);
    } finally {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      prefs.dispose();
    }
  });
  test(
    'failed appearance is not replayed; latest successful mode survives restart',
    () async {
      final store = _DelayedStore();
      final prefs = await DesktopPreferences.load(store);
      addTearDown(prefs.dispose);
      expect(appearanceMode(prefs.value.appearance), ThemeMode.system);
      final failed = expectLater(
        prefs.update((v) => v.copyWith(appearance: 'dark')),
        throwsStateError,
      );
      await store.started.future;
      final next = prefs.update((v) => v.copyWith(closeAction: 'quit'));
      await Future<void>.delayed(Duration.zero);
      expect(store.calls, 1);
      store.gate.complete();
      await failed;
      await next;
      expect(store.saved!.appearance, 'system');
      await Future.wait([
        for (final mode in ['light', 'dark'])
          prefs.update((v) => v.copyWith(appearance: mode)),
      ]);
      final restarted = await DesktopPreferences.load(store);
      addTearDown(restarted.dispose);
      expect(restarted.value.appearance, 'dark');
      expect(restarted.value.closeAction, 'quit');
    },
  );
  testWidgets('shared appearance persists locally', (tester) async {
    tester.view.physicalSize = const Size(1440, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (daemon, controller, store) = await _pumpPage(tester);
    try {
      expect(find.text('界面语言'), findsOneWidget);
      expect(find.text('外观'), findsOneWidget);
      final language = find.byKey(const ValueKey('language-dropdown'));
      final appearance = find.byKey(const ValueKey('appearance-dropdown'));
      expect(language, findsOneWidget);
      expect(appearance, findsOneWidget);
      expect(
        tester.getCenter(appearance).dy,
        greaterThan(tester.getCenter(find.text('界面语言')).dy),
      );
      await tester.tap(appearance);
      await tester.pumpAndSettle();
      await tester.tap(find.text('浅色').last);
      await tester.pumpAndSettle();
      expect(store.saved!.appearance, 'light');
      await tester.tap(language);
      await tester.pumpAndSettle();
      await tester.tap(find.text('English').last);
      await tester.pumpAndSettle();
      final restored = await DesktopPreferences.load(store);
      addTearDown(restored.dispose);
      expect(restored.value.appearance, 'light');
      expect(restored.value.language, 'en');
      expect(daemon.patches, isEmpty);
    } finally {
      controller.dispose();
    }
  });
  testWidgets('appearance uses the same dropdown as the other rows', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (daemon, controller, _) = await _pumpPage(tester);
    try {
      // The desktop column draws its own compact chevron dropdown; the shared
      // bare Material picker stays with the phone settings screen.
      expect(find.byType(AppearancePicker), findsNothing);
      final language = tester.widget<DropdownButton<String>>(
        find.byKey(const ValueKey('language-dropdown')),
      );
      final appearance = tester.widget<DropdownButton<String>>(
        find.byKey(const ValueKey('appearance-dropdown')),
      );
      for (final row in [language, appearance]) {
        expect(row.isDense, isTrue);
        expect(row.style?.fontSize, 12.5);
        final icon = row.icon! as Icon;
        expect(icon.size, 16);
        expect(icon.icon, Icons.keyboard_arrow_down_rounded);
        expect(row.dropdownColor, language.dropdownColor);
      }
      expect(appearance.dropdownColor, language.dropdownColor);
      expect(appearance.style?.color, language.style?.color);
      // Both rows sit under the same underline-less wrapper.
      expect(
        find.ancestor(
          of: find.byKey(const ValueKey('appearance-dropdown')),
          matching: find.byType(DropdownButtonHideUnderline),
        ),
        findsOneWidget,
      );
      expect(
        find.ancestor(
          of: find.byKey(const ValueKey('language-dropdown')),
          matching: find.byType(DropdownButtonHideUnderline),
        ),
        findsOneWidget,
      );
    } finally {
      controller.dispose();
    }
  });
  testWidgets('cancel preserves mode; confirm sends one patch', (tester) async {
    tester.view.physicalSize = const Size(1440, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (daemon, controller, _) = await _pumpPage(tester, emptyCode: true);
    try {
      await tester.tap(find.text('安全'));
      await tester.pumpAndSettle();
      await _pick(tester, '仅临时验证码', '仅固定验证码');
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(daemon.patches, isEmpty);
      await _pick(tester, '仅临时验证码', '仅固定验证码');
      await tester.enterText(find.byType(TextField), 'Ab12Cd');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(daemon.patches.single, {
        'pairing_mode': 'custom',
        'pairing_custom_code': 'Ab12Cd',
      });
      expect(find.text('Ab12Cd'), findsOneWidget);
    } finally {
      controller.dispose();
    }
  });
  testWidgets('settings header stays fixed across scroll and tabs', (
    tester,
  ) async {
    // F-11 removed four decorative groups from the General tab, so the
    // previous 420 px tall surface no longer overflows; use a shorter one to
    // keep exercising the fixed header over a scrollable body.
    tester.view.physicalSize = const Size(980, 240);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (_, controller, _) = await _pumpPage(tester);
    try {
      final title = tester.getTopLeft(find.text('设置'));
      final tabs = tester.getTopLeft(find.text('常规'));
      final body = find.byType(SingleChildScrollView);
      final scroll = find
          .descendant(of: body, matching: find.byType(Scrollable))
          .first;
      await tester.drag(body.first, const Offset(0, -180));
      await tester.pumpAndSettle();
      expect(
        tester.state<ScrollableState>(scroll).position.pixels,
        greaterThan(0),
      );
      for (final tab in ['画质', '网络', '常规']) {
        expect(tester.getTopLeft(find.text('设置')), title);
        expect(tester.getTopLeft(find.text('常规')), tabs);
        await tester.tap(find.text(tab));
        await tester.pumpAndSettle();
        expect(tester.state<ScrollableState>(scroll).position.pixels, 0);
        expect(find.text('诊断日志'), findsNothing);
      }
    } finally {
      controller.dispose();
    }
  });

  testWidgets('writes every change immediately and has no save button', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final (daemon, controller, store) = await _pumpPage(tester);

    expect(find.text('保存'), findsNothing);

    // 画质: resolution and frame rate go straight to the daemon.
    await tester.tap(find.text('画质'));
    await tester.pumpAndSettle();
    await _pick(tester, '智能（自动）', '4K · 3840×2160');
    expect(daemon.patches.last['resolution'], '2160p');
    await _pick(tester, '60 fps', '165 fps');
    expect(daemon.patches.last['fps'], 165);

    // 安全: the third pairing mode exists and is written as pairing_mode.
    await tester.tap(find.text('安全'));
    await tester.pumpAndSettle();
    await _pick(tester, '仅临时验证码', '临时 + 固定验证码');
    expect(daemon.patches.last['pairing_mode'], 'both');

    // 常规: the one remaining client-only choice (what closing the window
    // does, consumed by desktop/main.dart) lands in the local store, never in
    // the daemon. F-11 removed the five switches that had no consumer.
    final before = daemon.patches.length;
    await tester.tap(find.text('常规'));
    await tester.pumpAndSettle();
    await _pick(tester, '隐藏至系统托盘', '退出程序');
    expect(daemon.patches.length, before);
    expect(store.saved?.closeAction, 'quit');

    // The controller keeps a 5 s signaling poll armed; dispose it inside the
    // test body so the timer is gone before the framework checks for leaks.
    controller.dispose();
    await tester.pump();
  });
}
