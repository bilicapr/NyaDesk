import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/settings.dart';
import 'package:nyadesk_ui/strings.dart';

Widget page(
  List<Object> writes, {
  bool embedded = true,
  bool host = true,
  String language = 'system',
}) {
  Preference<T> pref<T extends Object>(T value) =>
      (value: value, change: writes.add);
  final settings = SharedSettingsPage(
    embedded: embedded,
    locale: NyaStrings.localeFor(language),
    language: pref(language),
    theme: pref('system'),
    insecureHttp: pref(false),
    network: const [Text('server')],
    customCode: const Text('code editor'),
    host: !host
        ? null
        : HostSettings(
            control: pref(true),
            pairing: pref('temporary'),
            bothCodes: embedded,
            resolution: pref('legacy'),
            codec: pref('av1'),
            fps: pref(75),
            bitrateKbps: pref(8500),
            extraRates: const [60, 165],
            extraBitrates: const [24000],
          ),
  );
  return MaterialApp(home: embedded ? Scaffold(body: settings) : settings);
}

Future<void> tap(WidgetTester tester, String text) async {
  await tester.tap(find.text(text).last);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'desktop updates labels and picker without rewriting language tags',
    (tester) async {
      final writes = <Object>[];
      for (final (tag, label, tab, system) in [
        ('zh', '界面语言', '常规', '跟随系统'),
        ('zh-Hans', '界面语言', '常规', '跟随系统'),
        ('zh-Hant', '應用程式語言', '一般', '跟隨系統'),
        ('ja', 'アプリの言語', '一般', 'システム設定に従う'),
        ('en', 'App language', 'General', 'Follow system'),
      ]) {
        await tester.pumpWidget(page(writes, language: tag));
        expect(find.text(label), findsOneWidget);
        expect(find.text(tab), findsOneWidget);
        expect(find.text(system), findsWidgets);
        final menu = tester.widget<DropdownButton<String>>(
          find.byType(DropdownButton<String>),
        );
        expect(menu.value, tag);
        expect(menu.items, hasLength(5));
      }
      expect(writes, isEmpty);
      await tap(tester, 'English');
      await tap(tester, '日本語');
      expect(writes, ['ja']);
    },
  );
  testWidgets(
    'host options preserve external values and write only selections',
    (tester) async {
      final writes = <Object>[];
      await tester.pumpWidget(page(writes));
      await tap(tester, 'Video quality');
      for (final label in ['legacy', 'av1', '75 fps', '8500 kbps']) {
        expect(find.text(label), findsOneWidget);
      }
      await tap(tester, '75 fps');
      await tap(tester, '75 fps');
      expect(writes, isEmpty);
      await tap(tester, '75 fps');
      await tap(tester, '165 fps');
      await tap(tester, '8500 kbps');
      await tap(tester, '24 Mbps');
      await tap(tester, 'Security');
      expect(find.text('code editor'), findsOneWidget);
      await tap(tester, 'Temporary only');
      await tap(tester, 'Temporary + custom');
      expect(writes, [165, 24000, 'both']);
    },
  );
  testWidgets(
    'losing host capability resets the tab and keeps HTTP accessible',
    (tester) async {
      final writes = <Object>[];
      await tester.pumpWidget(page(writes));
      await tap(tester, 'Security');
      await tester.pumpWidget(page(writes, host: false));
      expect(find.text('App language'), findsOneWidget);
      for (final label in ['Security', 'Video quality', 'code editor']) {
        expect(find.text(label), findsNothing);
      }
      await tap(tester, 'Network');
      expect(find.text('server'), findsOneWidget);
      await tester.tap(find.byType(Switch));
      expect(writes, [true]);
    },
  );
  testWidgets(
    'narrow mobile uses continuous sections and canonical language tags',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(375, 760);
      addTearDown(tester.view.reset);
      final writes = <Object>[];
      await tester.pumpWidget(page(writes, embedded: false));
      expect(find.byType(SingleChildScrollView), findsOneWidget);
      for (final label in [
        'Settings',
        'Signaling & network',
        'Privacy & permissions',
        'Host video quality',
      ]) {
        expect(find.text(label), findsOneWidget);
      }
      await tester.tap(find.byType(DropdownButton<String>).first);
      await tester.pumpAndSettle();
      await tap(tester, '简体中文');
      expect(writes, ['zh-Hans']);
      await tester.pumpWidget(page(writes, embedded: false, host: false));
      expect(find.text('Host video quality'), findsNothing);
      expect(find.text('code editor'), findsNothing);
      expect(find.byType(Switch), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
