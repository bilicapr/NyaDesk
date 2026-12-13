import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/devices.dart';
import 'package:nyadesk_ui/strings.dart';

void main() {
  test('recents sort by timestamp; favorites include unused devices', () {
    final dir = DeviceDirectory(const [
      DeviceEntry(id: 'a', onPick: null, lastUsed: 1),
      DeviceEntry(id: 'b', onPick: null, favorite: true),
      DeviceEntry(id: 'c', onPick: null, lastUsed: 9, favorite: true),
      DeviceEntry(id: '', onPick: null, lastUsed: 12),
    ]);
    expect(dir.visible(limit: 1).single.id, 'c');
    expect(dir.visible().map((d) => d.id), ['c', 'a']);
    expect(dir.visible(favorites: true, byTime: false).map((d) => d.id), [
      'b',
      'c',
    ]);
  });
  testWidgets('star action is only sent once while pending', (tester) async {
    final gate = Completer<void>();
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DeviceList(
            strings: NyaStrings(const Locale('en')),
            items: [
              DeviceEntry(
                id: '123',
                onPick: null,
                onStar: () {
                  calls++;
                  return gate.future;
                },
              ),
            ],
          ),
        ),
      ),
    );
    final star = find.byIcon(Icons.star_border_rounded);
    await tester.tap(star);
    await tester.pump();
    await tester.tap(star);
    expect(calls, 1);
    gate.complete();
    await tester.pumpAndSettle();
    await tester.tap(star);
    await tester.pumpAndSettle();
    expect(calls, 2);
  });
  testWidgets('assist input survives resize and repeated submit', (
    tester,
  ) async {
    final target = TextEditingController();
    addTearDown(target.dispose);
    final gate = Completer<void>();
    var calls = 0;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 740);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssistHome(
            strings: NyaStrings(const Locale('en')),
            target: target,
            directory: DeviceDirectory([]),
            onConnect: () {
              calls++;
              return gate.future;
            },
            busy: false,
            enabled: true,
            label: 'Device',
            hint: 'ID',
          ),
        ),
      ),
    );
    await tester.enterText(find.byType(TextField), 'abc123');
    tester.view.physicalSize = const Size(1280, 740);
    await tester.pumpAndSettle();
    expect(find.text('abc123'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.pump();
    await tester.tap(find.byIcon(Icons.play_arrow));
    expect(calls, 1);
    gate.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
