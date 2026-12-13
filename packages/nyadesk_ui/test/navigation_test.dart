import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/navigation.dart';

void main() {
  for (final mobile in [true, false]) {
    testWidgets('shared registry and resize: mobile=$mobile', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(375, 760);
      addTearDown(tester.view.reset);
      Widget blank(bool visible, ValueChanged<String> open) =>
          const SizedBox.shrink();
      await tester.pumpWidget(
        MaterialApp(
          home: SharedHome(
            pushSettings: mobile,
            assist: (_, _) => const TextField(),
            settings: blank,
            devices: mobile ? blank : null,
            share: mobile ? blank : null,
            me: mobile ? blank : null,
            favorites: mobile ? null : blank,
            logs: mobile ? null : blank,
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), 'keep me');
      tester.view.physicalSize = const Size(1280, 760);
      await tester.pumpAndSettle();
      expect(find.text('keep me'), findsOneWidget);
      expect(find.byType(NavigationBar), findsNothing);
      await tester.tap(find.byKey(const ValueKey('nav-display')));
      await tester.pumpAndSettle();
      expect(find.text('Window size'), findsOneWidget);
      expect(find.text('1280 × 760 dp'), findsOneWidget);
      tester.view.physicalSize = const Size(375, 760);
      await tester.pumpAndSettle();
      expect(find.text('375 × 760 dp'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('nav-assist')));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('nav-display')));
      await tester.pumpAndSettle();
      expect(find.text('Pixel ratio'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
