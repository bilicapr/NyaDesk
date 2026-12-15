import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/mobile/main.dart';
import 'package:nyadesk_ui/mobile/src/native/channel_port.dart';
import 'package:nyadesk_ui/mobile/src/native/nya_app.dart';
import 'package:nyadesk_ui/mobile/src/screens/session/session_controls.dart';
import 'package:nyadesk_ui/session_control.dart';
import 'package:nyadesk_ui/strings.dart';

class _FakePort implements NativePort {
  _FakePort()
    : state = {
        'platform': 'android',
        'canShare': true,
        'serverOnline': true,
        'engineRunning': true,
      };

  final calls = <(String, Object?)>[];
  final changes = StreamController<Object?>.broadcast(sync: true);
  final _files = StreamController<Snapshot>.broadcast(sync: true);
  final Snapshot state;

  @override
  Stream<Object?> get events => changes.stream;

  @override
  Stream<Snapshot> get fileTransfers => _files.stream;

  void publish(Snapshot updates) {
    state.addAll(updates);
    changes.add({
      'type': 'state',
      'state': {...state},
    });
  }

  @override
  Future<Object?> invoke(String method, [Object? arguments]) async {
    calls.add((method, arguments));
    if (method == 'getState') return {...state};
    if (method == 'monitorPower') return true;
    return null;
  }
}

Future<NyaApp> _start(WidgetTester tester, _FakePort port) async {
  final app = NyaApp(port: port);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox());
    app.dispose();
    await port.changes.close();
    await port._files.close();
  });
  await tester.pumpWidget(NyaDeskPhone(app: app));
  await tester.pumpAndSettle();
  return app;
}

const _t = NyaStrings(Locale('en'));
const _capabilities = SessionCapabilities(
  quality: true,
  audio: true,
  privacyScreen: true,
  clipboardSync: true,
  files: true,
  keyboard: true,
  touchMode: true,
  refreshVideo: true,
);

void main() {
  testWidgets('phone control centre forwards toggles and quality choices', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.reset);
    final app = NyaApp();
    addTearDown(app.dispose);
    final commands = <SessionCommand>[];
    final toggles = <(SessionToggle, bool)>[];

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topRight,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 544),
              child: SessionToolsPanel(
                app: app,
                openPanel: (_) {},
                togglePointer: () {},
                pointerOpen: false,
                mouseBarVisible: false,
                toggleMouseBar: () {},
                onClose: () {},
                onDismiss: () {},
                onModeSelected: () {},
                onDisconnect: () {},
                groups: buildSessionGroups(
                  capabilities: _capabilities,
                  snapshot: const SessionSnapshot(),
                  t: _t,
                ),
                onCommand: commands.add,
                onToggle: (toggle, value) => toggles.add((toggle, value)),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(tester.getSize(find.byType(SessionToolsPanel)).width, 320);
    // Every mobile control has a row in the shared sheet.
    for (final label in [
      'Frame rate',
      'Bitrate',
      'Resolution',
      'Codec',
      'Refresh video',
      'Privacy screen',
      'Clipboard sync',
      'Trackpad',
      'Send file',
      'Keyboard',
    ]) {
      expect(find.text(label), findsOneWidget, reason: label);
    }

    await tester.ensureVisible(
      find.widgetWithText(SwitchListTile, 'Privacy screen'),
    );
    await tester.tap(find.widgetWithText(SwitchListTile, 'Privacy screen'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(SwitchListTile, 'Clipboard sync'));
    await tester.pumpAndSettle();
    expect(toggles, [
      (SessionToggle.privacyScreen, true),
      (SessionToggle.clipboardSync, true),
    ]);

    await tester.ensureVisible(find.text('Resolution'));
    await tester.tap(find.text('Resolution'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1080p'));
    await tester.pumpAndSettle();
    expect(commands, [
      const SessionCommand('quality', {'resolution': '1080p'}),
    ]);
    expect(tester.takeException(), isNull);

    // The embedded sheet yields the drag to the panel's own scroll view.
    final scrollView = find.descendant(
      of: find.byType(SessionToolsPanel),
      matching: find.byType(SingleChildScrollView),
    );
    expect(scrollView, findsOneWidget);
    final scrollable = find
        .descendant(of: scrollView, matching: find.byType(Scrollable))
        .first;
    final position = tester.state<ScrollableState>(scrollable).position;
    expect(position.maxScrollExtent, greaterThan(0));
    await tester.drag(scrollView, const Offset(0, -240));
    await tester.pumpAndSettle();
    expect(position.pixels, greaterThan(0));
    expect(tester.takeException(), isNull);
  });

  testWidgets('phone tools route privacy and quality to the native channel', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (_) async => null,
    );
    final port = _FakePort();
    final app = await _start(tester, port);
    port.publish({
      'controller': {
        'sessionId': '44',
        'state': 'connected',
        'view': true,
        'control': true,
        'videoReady': true,
        'touchMode': 'trackpad',
      },
    });
    await tester.pumpAndSettle();
    expect(app.hasControl, isTrue);
    expect(find.byTooltip('Show session tools'), findsOneWidget);

    await tester.tap(find.byTooltip('Show session tools'));
    await tester.pumpAndSettle();
    expect(find.byType(SessionToolsPanel), findsOneWidget);

    await tester.ensureVisible(
      find.widgetWithText(SwitchListTile, 'Privacy screen'),
    );
    await tester.tap(find.widgetWithText(SwitchListTile, 'Privacy screen'));
    await tester.pumpAndSettle();
    final privacy = port.calls.lastWhere((call) => call.$1 == 'monitorPower');
    expect(privacy.$2, {'off': true, 'sessionId': '44'});
    // The local mirror must follow the switch, or the sheet snaps back off and
    // the exit banner never appears.
    expect(app.privacyScreenOn, isTrue);
    expect(
      tester
          .widget<SwitchListTile>(
            find.widgetWithText(SwitchListTile, 'Privacy screen'),
          )
          .value,
      isTrue,
    );
    expect(find.byType(SessionPrivacyBanner), findsOneWidget);

    final hide = find.descendant(
      of: find.byType(SessionToolsPanel),
      matching: find.byTooltip('Hide session tools'),
    );
    await tester.ensureVisible(hide);
    await tester.pumpAndSettle();
    await tester.tap(hide);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Exit privacy screen'));
    await tester.pumpAndSettle();
    final exit = port.calls.lastWhere((call) => call.$1 == 'monitorPower');
    expect(exit.$2, {'off': false, 'sessionId': '44'});
    expect(app.privacyScreenOn, isFalse);
    expect(find.byType(SessionPrivacyBanner), findsNothing);

    await tester.tap(find.byTooltip('Show session tools'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('Resolution'));
    await tester.tap(find.text('Resolution'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('1080p'));
    await tester.pumpAndSettle();
    final quality = port.calls.lastWhere((call) => call.$1 == 'quality');
    expect(quality.$2, {'sessionId': '44', 'resolution': '1080p'});
    expect(tester.takeException(), isNull);
  });

  testWidgets('view-only session keeps the disconnect control', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (_) async => null,
    );
    final port = _FakePort();
    final app = await _start(tester, port);
    port.publish({
      'controller': {
        'sessionId': '44',
        'state': 'connected',
        'view': true,
        'control': false,
        'videoReady': true,
        'touchMode': 'direct',
      },
    });
    await tester.pumpAndSettle();
    expect(app.canView, isTrue);
    expect(app.hasControl, isFalse);

    await tester.tap(find.byTooltip('Show session tools'));
    await tester.pumpAndSettle();
    expect(find.byType(SessionToolsPanel), findsOneWidget);
    // Leaving must stay possible without input control.
    expect(find.byTooltip('Disconnect'), findsOneWidget);
    expect(find.byTooltip('Keyboard'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
