import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/design.dart';
import 'package:nyadesk_ui/mobile/src/screens/session/control_centre_sheet.dart';
import 'package:nyadesk_ui/session_control.dart';
import 'package:nyadesk_ui/strings.dart';

/// The phone renders the same control-centre spec, but every submenu becomes a
/// nested modal sheet. These tests open those sheets, scroll the long ones,
/// close them, and check the shell hears exactly one command or switch change.
void main() {
  const t = NyaStrings(Locale('en'));

  Future<void> pumpSheet(
    WidgetTester tester, {
    required List<SessionGroupSpec> groups,
    ValueChanged<SessionCommand>? onCommand,
    void Function(SessionToggle, bool)? onToggle,
    bool embedded = false,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.reset);
    final sheet = SessionControlSheet(
      groups: groups,
      onCommand: onCommand ?? (_) {},
      onToggle: onToggle ?? (_, _) {},
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: NyaTheme.build(),
        home: Scaffold(
          // The tools panel scrolls the sheet inside its own view, so that
          // host hands the sheet an unbounded height.
          body: embedded ? SingleChildScrollView(child: sheet) : sheet,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  List<SessionGroupSpec> longGroups() => [
    SessionGroupSpec(SessionGroup.tools, 'Tools', Icons.handyman_outlined, [
      for (var i = 0; i < 16; i += 1)
        SessionItem.command(
          label: 'Action $i',
          icon: Icons.bolt_outlined,
          command: SessionCommand('test.action', i),
        ),
    ]),
  ];

  testWidgets('a quality group opens a submenu and reports one choice', (
    tester,
  ) async {
    final commands = <SessionCommand>[];
    final toggles = <(SessionToggle, bool)>[];
    await pumpSheet(
      tester,
      groups: buildSessionGroups(
        capabilities: const SessionCapabilities(quality: true),
        snapshot: const SessionSnapshot(fps: 60),
        t: t,
      ),
      onCommand: commands.add,
      onToggle: (toggle, value) => toggles.add((toggle, value)),
    );

    await tester.tap(find.text('Frame rate'));
    await tester.pumpAndSettle();
    expect(find.text('30 fps'), findsOneWidget);
    expect(find.text('120 fps'), findsOneWidget);
    final current = tester.widget<ListTile>(
      find.ancestor(of: find.text('60 fps'), matching: find.byType(ListTile)),
    );
    expect(current.selected, isTrue);

    await tester.tap(find.text('90 fps'));
    await tester.pumpAndSettle();

    expect(find.text('90 fps'), findsNothing);
    expect(commands, [
      const SessionCommand('quality', {'fps': 90}),
    ]);
    expect(toggles, isEmpty);
  });

  testWidgets('a long submenu scrolls and its last row is reachable', (
    tester,
  ) async {
    final commands = <SessionCommand>[];
    await pumpSheet(
      tester,
      groups: [
        SessionGroupSpec(
          SessionGroup.screen,
          'Display',
          Icons.monitor_outlined,
          [
            SessionItem.submenu(
              label: 'Select display',
              children: [
                for (var i = 0; i < 20; i += 1)
                  SessionItem.choice(
                    label: 'Monitor ${i + 1}',
                    command: SessionCommand('screen.index', i),
                    checked: i == 0,
                  ),
              ],
            ),
          ],
        ),
      ],
      onCommand: commands.add,
    );

    await tester.tap(find.text('Select display'));
    await tester.pumpAndSettle();
    expect(find.text('Monitor 1'), findsOneWidget);
    // Lazily built below the fold; scrolling must bring it in.
    expect(find.text('Monitor 20'), findsNothing);

    final scrollable = find.ancestor(
      of: find.text('Monitor 1'),
      matching: find.byType(Scrollable),
    );
    expect(scrollable, findsOneWidget);
    await tester.drag(scrollable, const Offset(0, -600));
    await tester.pumpAndSettle();

    expect(find.text('Monitor 20'), findsOneWidget);
    await tester.tap(find.text('Monitor 20'));
    await tester.pumpAndSettle();
    expect(commands, [const SessionCommand('screen.index', 19)]);
    expect(find.text('Monitor 20'), findsNothing);
  });

  testWidgets('a switch inside a submenu reports the new value once', (
    tester,
  ) async {
    final events = <(SessionToggle, bool)>[];
    await pumpSheet(
      tester,
      groups: [
        SessionGroupSpec(
          SessionGroup.devices,
          'Devices',
          Icons.mouse_outlined,
          [
            SessionItem.submenu(
              label: 'More switches',
              children: const [
                SessionItem.toggle(
                  label: 'Clipboard sync',
                  toggle: SessionToggle.clipboardSync,
                  checked: false,
                ),
              ],
            ),
          ],
        ),
      ],
      onToggle: (toggle, value) => events.add((toggle, value)),
    );

    await tester.tap(find.text('More switches'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clipboard sync'));
    await tester.pumpAndSettle();

    expect(events, [(SessionToggle.clipboardSync, true)]);
    expect(find.text('Clipboard sync'), findsNothing);
  });

  testWidgets('the floating-ball row reports the new allowed flag', (
    tester,
  ) async {
    final events = <(SessionToggle, bool)>[];
    List<SessionGroupSpec> groups(bool allowed) => [
      SessionGroupSpec(SessionGroup.more, 'More', Icons.more_horiz, [
        SessionItem.toggle(
          label: 'Hide the floating ball in full screen',
          toggle: SessionToggle.floatingBall,
          checked: !allowed,
        ),
      ]),
    ];

    await pumpSheet(
      tester,
      groups: groups(true),
      onToggle: (toggle, value) => events.add((toggle, value)),
    );
    await tester.tap(find.text('Hide the floating ball in full screen'));
    await tester.pumpAndSettle();
    // The switch shows "hidden" when the ball is allowed, but the shell stores
    // the callback value as the new allowed flag.
    expect(events, [(SessionToggle.floatingBall, false)]);

    events.clear();
    await pumpSheet(
      tester,
      groups: groups(false),
      onToggle: (toggle, value) => events.add((toggle, value)),
    );
    await tester.tap(find.text('Hide the floating ball in full screen'));
    await tester.pumpAndSettle();
    expect(events, [(SessionToggle.floatingBall, true)]);
  });

  testWidgets('an ordinary switch reports the value it will show', (
    tester,
  ) async {
    final events = <(SessionToggle, bool)>[];
    await pumpSheet(
      tester,
      groups: const [
        SessionGroupSpec(
          SessionGroup.security,
          'Security',
          Icons.shield_outlined,
          [
            SessionItem.toggle(
              label: 'Privacy screen',
              toggle: SessionToggle.privacyScreen,
              checked: false,
            ),
          ],
        ),
      ],
      onToggle: (toggle, value) => events.add((toggle, value)),
    );

    await tester.tap(find.text('Privacy screen'));
    await tester.pumpAndSettle();
    expect(events, [(SessionToggle.privacyScreen, true)]);
  });

  testWidgets('an embedded sheet leaves scrolling to its host', (tester) async {
    final commands = <SessionCommand>[];
    await pumpSheet(
      tester,
      groups: longGroups(),
      onCommand: commands.add,
      embedded: true,
    );
    expect(tester.takeException(), isNull);

    final last = find.text('Action 15');
    expect(last, findsOneWidget);
    expect(tester.getRect(last).bottom, greaterThan(640.0));

    await tester.drag(find.text('Action 0'), const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(tester.getRect(last).bottom, lessThanOrEqualTo(640.0));

    await tester.tap(last);
    await tester.pumpAndSettle();
    expect(commands, [const SessionCommand('test.action', 15)]);
  });

  testWidgets('a bounded sheet scrolls its own rows', (tester) async {
    final commands = <SessionCommand>[];
    await pumpSheet(tester, groups: longGroups(), onCommand: commands.add);
    // The bounded list builds lazily, so the last row only exists after a scroll.
    expect(find.text('Action 15'), findsNothing);

    await tester.drag(find.text('Action 1'), const Offset(0, -400));
    await tester.pumpAndSettle();
    final last = find.text('Action 15');
    expect(last, findsOneWidget);
    expect(tester.getRect(last).bottom, lessThanOrEqualTo(640.0));

    await tester.tap(last);
    await tester.pumpAndSettle();
    expect(commands, [const SessionCommand('test.action', 15)]);
  });
}
