import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/design.dart';
import 'package:nyadesk_ui/strings.dart';

void main() {
  test(
    'locale resolution preserves legacy desktop preferences and scripts',
    () {
      expect(NyaStrings.localeFor('system'), isNull);
      expect(NyaStrings.localeFor('zh'), NyaStrings.localeFor('zh-Hans'));
      for (final region in ['TW', 'HK', 'MO']) {
        final locale = Locale('zh', region);
        expect(NyaStrings(locale).language, 'zh-Hant');
        expect(
          NyaStrings.resolveLocales([locale], NyaStrings.supported),
          NyaStrings.localeFor('zh-Hant'),
        );
      }
      expect(
        NyaStrings.resolveLocales(const [
          Locale('fr'),
          Locale('ja'),
        ], NyaStrings.supported),
        const Locale('ja'),
      );
      expect(
        NyaStrings.resolveLocales(null, NyaStrings.supported),
        const Locale('en'),
      );
    },
  );
  test('four translations preserve substitutions and unknown keys', () {
    for (final entry in const {
      'en': 'Settings',
      'zh-Hans': '设置',
      'zh-Hant': '設定',
      'ja': '設定',
    }.entries) {
      final t = NyaStrings(NyaStrings.localeFor(entry.key)!);
      expect(t.language, entry.key);
      expect(t.text('settings'), entry.value);
      expect(t.text('activeViewers', {'count': 23}), contains('23'));
      expect(t.text('missing.key'), 'missing.key');
    }
  });
  for (final brightness in Brightness.values) {
    testWidgets('shared surfaces inherit $brightness', (tester) async {
      final theme = NyaTheme.create(brightness);
      final colors = DesktopPalette(brightness);
      expect(theme.brightness, brightness);
      expect(theme.scaffoldBackgroundColor, colors.background);
      expect(theme.colorScheme.onSurface, colors.text);
      expect(theme.cardTheme.color, colors.surface);
      expect(theme.inputDecorationTheme.fillColor, colors.surfaceRaised);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: const Scaffold(
            body: Panel(
              child: NyaCard(title: 'Status', child: StatusPill(online: true)),
            ),
          ),
        ),
      );
      expect(find.text('Status'), findsOneWidget);
      expect(
        find.text(const NyaStrings(Locale('en')).text('online')),
        findsOneWidget,
      );
      expect(tester.element(find.byType(Panel)).nya.brightness, brightness);
    });
  }
}
