import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/nyadesk_ui.dart';

void main() {
  test('accept existing preference values and fall back safely', () {
    for (final mode in ThemeMode.values) {
      expect(appearanceMode(mode.name), mode);
    }
    expect(appearanceMode(null), ThemeMode.system);
    expect(appearanceMode('legacy'), ThemeMode.system);
  });
  for (final (locale, system, dark) in const [
    (Locale('en'), 'Follow system', 'Dark'),
    (Locale('zh', 'CN'), '跟随系统', '深色'),
    (Locale('zh', 'TW'), '跟隨系統', '深色'),
    (Locale('ja'), 'システム設定に従う', 'ダーク'),
  ]) {
    testWidgets('pick dark: $locale', (tester) async {
      final changes = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 150,
              child: AppearancePicker(
                value: 'legacy',
                locale: locale,
                onChanged: changes.add,
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text(system));
      await tester.pumpAndSettle();
      await tester.tap(find.text(dark).last);
      await tester.pumpAndSettle();
      expect(changes, ['dark']);
      expect(tester.takeException(), isNull);
    });
  }
}
