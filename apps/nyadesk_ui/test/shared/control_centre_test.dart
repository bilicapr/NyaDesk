import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/design.dart';
import 'package:nyadesk_ui/desktop/widgets/control_centre.dart';
import 'package:nyadesk_ui/session_control.dart';
import 'package:nyadesk_ui/strings.dart';

/// The desktop control centre is hover-driven: the pointer leaves a row on its
/// way to the fly-out beside it. These tests drive a real mouse across that gap
/// and check that the submenu survives the trip, stays on screen at 720p, and
/// reports the floating-ball switch as the new *allowed* value.
void main() {
  const t = NyaStrings(Locale('en'));

  Finder row(int group, int item) =>
      find.byKey(ValueKey('control-centre-row-$group:$item'));
  final flyout = find.byKey(const ValueKey('control-centre-flyout'));

  Future<void> pumpCentre(
    WidgetTester tester, {
    required List<SessionGroupSpec> groups,
    ValueChanged<SessionCommand>? onCommand,
    void Function(SessionToggle, bool)? onToggle,
    VoidCallback? onDismiss,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 720);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: NyaTheme.build(),
        home: Scaffold(
          body: ControlCentre(
            groups: groups,
            onCommand: onCommand ?? (_) {},
            onToggle: onToggle ?? (_, _) {},
            onDismiss: onDismiss ?? () {},
          ),
        ),
      ),
    );
    await tester.pump();
  }

  List<SessionGroupSpec> hoverGroups() => [
    SessionGroupSpec(SessionGroup.display, 'Quality', Icons.tune, [
      SessionItem.submenu(
        label: 'Frame rate',
        icon: Icons.speed,
        children: [
          for (final fps in const [30, 60, 90, 120])
            SessionItem.choice(
              label: '$fps fps',
              command: SessionCommand('quality', {'fps': fps}),
              checked: fps == 60,
            ),
        ],
      ),
      SessionItem.submenu(
        label: 'Resolution',
        icon: Icons.aspect_ratio,
        children: const [
          SessionItem.choice(
            label: 'Native',
            command: SessionCommand('quality', {'resolution': 'native'}),
            checked: true,
          ),
          SessionItem.choice(
            label: '1080p',
            command: SessionCommand('quality', {'resolution': '1080p'}),
            checked: false,
          ),
        ],
      ),
    ]),
  ];

  List<SessionGroupSpec> tallGroups() => [
    SessionGroupSpec(SessionGroup.tools, 'Tools', Icons.handyman_outlined, [
      for (var i = 0; i < 12; i += 1)
        SessionItem.command(
          label: 'Action $i',
          command: SessionCommand('test.action', i),
        ),
      SessionItem.submenu(
        label: 'Monitors',
        icon: Icons.monitor_outlined,
        children: [
          for (var i = 0; i < 16; i += 1)
            SessionItem.choice(
              label: 'Monitor ${i + 1}',
              command: SessionCommand('screen.index', i),
              checked: i == 0,
            ),
        ],
      ),
    ]),
  ];

  testWidgets('hovering into the flyout across the gap keeps it open', (
    tester,
  ) async {
    await pumpCentre(tester, groups: hoverGroups());
    expect(flyout, findsNothing);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(200, 620));
    addTearDown(mouse.removePointer);

    await mouse.moveTo(tester.getCenter(row(0, 0)));
    await tester.pumpAndSettle();
    expect(flyout, findsOneWidget);
    expect(
      find.descendant(of: flyout, matching: find.text('30 fps')),
      findsOneWidget,
    );

    final rowRect = tester.getRect(row(0, 0));
    final flyoutRect = tester.getRect(flyout);

    // The flyout is 8px to the left of the menu. Reaching it means leaving the
    // row first; the short close delay must cover the gap.
    await mouse.moveTo(Offset(flyoutRect.right + 4, rowRect.center.dy));
    await tester.pump(const Duration(milliseconds: 80));
    expect(flyout, findsOneWidget);
    expect(flyoutRect.right, lessThan(rowRect.left));

    await mouse.moveTo(flyoutRect.center);
    await tester.pump(const Duration(milliseconds: 300));
    expect(flyout, findsOneWidget);
    expect(
      find.descendant(of: flyout, matching: find.text('30 fps')),
      findsOneWidget,
    );

    // Entering another submenu row cancels the pending close and swaps content.
    await mouse.moveTo(tester.getCenter(row(0, 1)));
    await tester.pump(const Duration(milliseconds: 300));
    expect(flyout, findsOneWidget);
    expect(
      find.descendant(of: flyout, matching: find.text('Native')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: flyout, matching: find.text('30 fps')),
      findsNothing,
    );

    await mouse.moveTo(const Offset(200, 620));
    await tester.pump(const Duration(milliseconds: 300));
    expect(flyout, findsNothing);
  });

  testWidgets('tapping a submenu row still opens and closes it', (
    tester,
  ) async {
    await pumpCentre(tester, groups: hoverGroups());

    await tester.tap(row(0, 0));
    await tester.pumpAndSettle();
    expect(flyout, findsOneWidget);
    expect(
      find.descendant(of: flyout, matching: find.text('60 fps')),
      findsOneWidget,
    );

    await tester.tap(row(0, 0));
    await tester.pumpAndSettle();
    expect(flyout, findsNothing);
  });

  testWidgets(
    'a bottom-row submenu is clamped into a 720p viewport and scrolls',
    (tester) async {
      final commands = <SessionCommand>[];
      await pumpCentre(tester, groups: tallGroups(), onCommand: commands.add);

      await tester.tap(row(0, 12));
      await tester.pumpAndSettle();
      expect(flyout, findsOneWidget);

      final flyoutRect = tester.getRect(flyout);
      final anchorRect = tester.getRect(row(0, 12));
      // The anchor row sits near the bottom of the menu; the flyout must be
      // lifted so every pixel stays inside the 1280x720 stage.
      expect(flyoutRect.top, greaterThanOrEqualTo(8.0));
      expect(flyoutRect.left, greaterThanOrEqualTo(8.0));
      expect(flyoutRect.right, lessThanOrEqualTo(1280.0 - 8.0));
      expect(flyoutRect.bottom, lessThanOrEqualTo(720.0 - 8.0));
      expect(flyoutRect.top, lessThan(anchorRect.top));
      expect(flyoutRect.height, 420.0);

      final last = find.text('Monitor 16');
      expect(tester.getRect(last).top, greaterThan(flyoutRect.bottom));

      final scrollable = find.descendant(
        of: flyout,
        matching: find.byType(Scrollable),
      );
      expect(scrollable, findsOneWidget);
      await tester.drag(scrollable, const Offset(0, -400));
      await tester.pumpAndSettle();
      expect(tester.getRect(last).bottom, lessThanOrEqualTo(flyoutRect.bottom));

      await tester.tap(last);
      await tester.pumpAndSettle();
      expect(commands, [const SessionCommand('screen.index', 15)]);
    },
  );

  testWidgets('the floating-ball row reports the new allowed flag', (
    tester,
  ) async {
    final events = <(SessionToggle, bool)>[];
    void record(SessionToggle toggle, bool value) =>
        events.add((toggle, value));

    await pumpCentre(
      tester,
      groups: buildSessionGroups(
        capabilities: const SessionCapabilities(floatingBall: true),
        snapshot: const SessionSnapshot(floatingBall: true),
        t: t,
      ),
      onToggle: record,
    );
    await tester.tap(find.text('Hide the floating ball in full screen'));
    await tester.pumpAndSettle();
    // The row is checked by what it hides, but the callback carries the flag
    // the shell stores: hiding turns the ball off.
    expect(events, [(SessionToggle.floatingBall, false)]);

    events.clear();
    await pumpCentre(
      tester,
      groups: buildSessionGroups(
        capabilities: const SessionCapabilities(floatingBall: true),
        snapshot: const SessionSnapshot(floatingBall: false),
        t: t,
      ),
      onToggle: record,
    );
    await tester.tap(find.text('Hide the floating ball in full screen'));
    await tester.pumpAndSettle();
    expect(events, [(SessionToggle.floatingBall, true)]);
  });

  testWidgets('disposing the menu cancels a pending close timer', (
    tester,
  ) async {
    await pumpCentre(tester, groups: hoverGroups());
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(200, 620));
    addTearDown(mouse.removePointer);

    await mouse.moveTo(tester.getCenter(row(0, 0)));
    await tester.pumpAndSettle();
    expect(flyout, findsOneWidget);

    // Leaving schedules the close; the widget is then disposed before it fires.
    await mouse.moveTo(const Offset(200, 620));
    await tester.pump(const Duration(milliseconds: 100));
    expect(flyout, findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    // No pump past the delay: a timer leaked past dispose would still be
    // pending when the binding checks for it at the end of this test.
  });
}
