import 'package:nyadesk_ui/navigation.dart' show SidebarItem;
import 'package:nyadesk_ui/nyadesk_ui.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/mobile/main.dart';
import 'package:nyadesk_ui/domain/connection_target.dart';
import 'package:nyadesk_ui/mobile/src/native/channel_port.dart';
import 'package:nyadesk_ui/mobile/src/native/nya_app.dart';
import 'package:nyadesk_ui/mobile/src/screens/remote_session.dart';
import 'package:nyadesk_ui/mobile/src/screens/session/remote_viewport.dart';
import 'package:nyadesk_ui/mobile/src/screens/session/session_controls.dart';
import 'package:nyadesk_ui/mobile/src/strings.dart';

class FakeNativePort implements NativePort {
  Future<bool> Function(String)? saveTheme;
  FakeNativePort({String platform = 'android'})
    : state = {
        'platform': platform,
        'canShare': platform == 'android',
        'serverOnline': true,
        'engineRunning': true,
      };

  final calls = <(String, Object?)>[];
  final changes = StreamController<Object?>.broadcast(sync: true);
  final fileTransferEvents = StreamController<Snapshot>.broadcast(sync: true);
  final Snapshot state;
  Completer<Object?>? pendingGet;
  PlatformException? connectFailure;

  @override
  Stream<Object?> get events => changes.stream;

  @override
  Stream<Snapshot> get fileTransfers => fileTransferEvents.stream;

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
    switch (method) {
      case 'getState':
        return pendingGet?.future ?? {...state};
      case 'theme':
        final value = readMap(arguments)['value'] as String;
        if (await saveTheme?.call(value) == false) return false;
        publish({'theme': value});
        return null;
      case 'language':
        publish({method: readMap(arguments)['value']});
      case 'connect':
        final failure = connectFailure;
        if (failure != null) throw failure;
      case 'disconnect':
        publish({
          'controller': const {'state': 'idle'},
        });
      case 'touchMode':
        publish({
          'controller': {
            ...readMap(state['controller']),
            'touchMode': readMap(arguments)['value'],
          },
        });
    }
    return null;
  }
}

Future<NyaApp> start(WidgetTester tester, FakeNativePort port) async {
  final app = NyaApp(port: port);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox());
    app.dispose();
    await port.changes.close();
    await port.fileTransferEvents.close();
  });
  await tester.pumpWidget(NyaDeskPhone(app: app));
  await tester.pumpAndSettle();
  return app;
}

void main() {
  testWidgets('phone shell keeps its four tabs', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 800);
    addTearDown(tester.view.reset);
    await start(tester, FakeNativePort());
    expect(find.byType(NavigationBar), findsOneWidget);
    for (final id in ['devices', 'assist', 'me']) {
      expect(find.byKey(ValueKey('nav-$id')), findsOneWidget);
    }
    // The shared package must not add entries to the phone navigation.
    expect(find.byType(SidebarItem), findsNothing);
  });
  test('theme saves serialize and failed last request rolls back', () async {
    final port = FakeNativePort();
    final app = NyaApp(port: port);
    addTearDown(() async {
      app.dispose();
      await port.changes.close();
      await port.fileTransferEvents.close();
    });
    await app.init();
    final entered = Completer<void>();
    final release = Completer<bool>();
    port.saveTheme = (value) async {
      if (value == 'dark') {
        entered.complete();
        return release.future;
      }
      return false;
    };
    final first = app.setTheme('dark');
    await entered.future;
    final latest = app.setTheme('light');
    expect(app.theme, 'light');
    release.complete(true);
    await Future.wait([first, latest]);
    expect(app.theme, 'dark');
    expect(port.state['theme'], 'dark');
    port.saveTheme = null;
    await app.setTheme('light');
    expect(app.theme, 'light');
  });
  test('preserves case-sensitive codes and normalizes grouped device IDs', () {
    expect(ConnectionTarget.parse('  aB1234  ')?.value, 'aB1234');
    expect(ConnectionTarget.parse('123-456')?.value, '123456');
    expect(ConnectionTarget.parse('abc def ghJ')?.value, 'ABCDEFGHJ');
    expect(ConnectionTarget.parse('ABC DEF GHJ')?.isPairingCode, isFalse);
    expect(ConnectionTarget.parse('aB1-234'), isNull);
  });

  test(
    'uses the latest native event and enforces remote input permission',
    () async {
      final port = FakeNativePort()..pendingGet = Completer<Object?>();
      final app = NyaApp(port: port);
      addTearDown(() async {
        app.dispose();
        await port.changes.close();
      });
      final initialized = app.init();
      port.publish({
        'controller': {
          'sessionId': '12',
          'state': 'connected',
          'view': true,
          'control': false,
        },
      });
      port.pendingGet!.complete({
        'controller': {'state': 'idle'},
      });
      await initialized;
      expect(app.sessionId, '12');
      expect(app.canView, isTrue);
      expect(app.hasControl, isFalse);
      expect(await app.sendText('hello'), isFalse);
      expect(await app.combo([4]), isFalse);
      expect(port.calls.map((call) => call.$1), ['getState']);
      port.publish({
        'controller': {
          'sessionId': '12',
          'state': 'connected',
          'view': true,
          'control': true,
        },
      });
      expect(await app.sendText('hello'), isTrue);
      expect(port.calls.last.$1, 'keyboard');
      expect(port.calls.last.$2, {'text': 'hello', 'sessionId': '12'});
    },
  );

  testWidgets(
    'shows Android navigation keys only when the peer reports Android',
    (tester) async {
      tester.view.physicalSize = const Size(360, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        (_) async => null,
      );
      final port = FakeNativePort();
      final app = await start(tester, port);
      const connected = {
        'sessionId': '55',
        'state': 'connected',
        'view': true,
        'control': true,
        'videoReady': true,
        'touchMode': 'direct',
      };
      port.publish({'controller': connected});
      await tester.pumpAndSettle();
      expect(app.peerPlatform, '');
      expect(app.peerIsAndroid, isFalse);
      expect(find.byTooltip('Navigation'), findsNothing);
      // Navigation lives inside the floating tools panel.
      await tester.tap(find.byTooltip('Show session tools'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Navigation'), findsNothing);

      port.publish({
        'controller': {...connected, 'peerPlatform': ' Android '},
      });
      await tester.pumpAndSettle();
      expect(app.peerPlatform, 'Android');
      expect(app.peerIsAndroid, isTrue);
      expect(find.byTooltip('Navigation'), findsOneWidget);

      await tester.tap(find.byTooltip('Navigation'));
      await tester.pumpAndSettle();
      final nav = find.byType(SessionNavigationKeys);
      expect(nav, findsOneWidget);
      await tester.tap(
        find.descendant(of: nav, matching: find.byTooltip('Back')),
      );
      await tester.pumpAndSettle();
      expect(port.calls.last.$1, 'keyCombo');
      expect(port.calls.last.$2, {
        'sessionId': '55',
        'codes': [0x29],
      });
      await tester.tap(
        find.descendant(of: nav, matching: find.byTooltip('Home')),
      );
      await tester.pumpAndSettle();
      expect(port.calls.last.$2, {
        'sessionId': '55',
        'codes': [0x4a],
      });
      await tester.tap(
        find.descendant(of: nav, matching: find.byTooltip('Recent apps')),
      );
      await tester.pumpAndSettle();
      expect(port.calls.last.$2, {
        'sessionId': '55',
        'codes': [0xe2, 0x2b],
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'failed lookup stays on Assist and passes the pairing code unchanged',
    (tester) async {
      final port = FakeNativePort()
        ..connectFailure = PlatformException(code: 'peerOffline');
      final app = await start(tester, port);
      await app.connect('aB1234', '', true);
      await tester.pumpAndSettle();
      expect(find.byType(RemoteSessionPage), findsNothing);
      expect(find.text('The remote device is unavailable'), findsOneWidget);
      expect(port.calls.last.$1, 'connect');
      expect(port.calls.last.$2, {
        'target': 'aB1234',
        'password': '',
        'viewOnly': true,
      });
    },
  );

  testWidgets(
    'opens one remote route for native authorization and retains terminal retry',
    (tester) async {
      final port = FakeNativePort();
      await start(tester, port);
      port.publish({
        'connecting': true,
        'controller': {'state': 'connecting'},
      });
      await tester.pump();
      expect(find.byType(RemoteSessionPage), findsNothing);
      const authorization = {'sessionId': '1', 'state': 'authorizing'};
      port.publish({'controller': authorization});
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.text('The remote device must approve this session.'),
        findsOneWidget,
      );
      port.publish({'controller': authorization});
      await tester.pump();
      expect(
        find.byType(RemoteSessionPage, skipOffstage: false),
        findsOneWidget,
      );
      port.publish({
        'connecting': false,
        'controller': {'sessionId': '1', 'state': 'closed'},
      });
      await tester.pumpAndSettle();
      expect(find.widgetWithText(FilledButton, 'Reconnect'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(find.byType(RemoteSessionPage, skipOffstage: false), findsNothing);
      expect(find.text('Remote assistance'), findsOneWidget);
    },
  );

  testWidgets(
    'iOS background close without a session id keeps Reconnect reachable',
    (tester) async {
      final port = FakeNativePort(platform: 'ios');
      final app = await start(tester, port);
      port.publish({
        'controller': {
          'sessionId': '42',
          'state': 'connected',
          'view': true,
          'control': false,
        },
      });
      // No video frame yet: the waiting-video notice animates continuously,
      // so advance it explicitly instead of waiting for all frames to settle.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(
        find.byType(RemoteSessionPage, skipOffstage: false),
        findsOneWidget,
      );
      // IOSClient ends the session on background with state=closed and no
      // session id, but keeps its retry credentials. The remote page must
      // survive that snapshot so the one-tap Reconnect is still offered.
      port.publish({
        'controller': {'sessionId': '', 'state': 'closed'},
      });
      await tester.pumpAndSettle();
      expect(app.sessionEnded, isTrue);
      expect(
        find.byType(RemoteSessionPage, skipOffstage: false),
        findsOneWidget,
      );
      final reconnect = find.widgetWithText(FilledButton, 'Reconnect');
      expect(reconnect, findsOneWidget);
      await tester.tap(reconnect);
      await tester.pump();
      expect(port.calls.where((call) => call.$1 == 'retry'), hasLength(1));
    },
  );

  testWidgets('Android keeps the current pairing code hidden until revealed', (
    tester,
  ) async {
    final port = FakeNativePort();
    await start(tester, port);
    port.publish({
      'pairingCode': 'Ab1234',
      'host': {'enabled': true, 'capture': true},
    });
    await tester.tap(find.text('Share'));
    await tester.pumpAndSettle();
    expect(find.text('Ab1234'), findsNothing);
    await tester.tap(find.byTooltip('Show pairing code'));
    await tester.pumpAndSettle();
    expect(find.text('Ab1234'), findsOneWidget);
    port.publish({'pairingCode': 'Bc1234'});
    await tester.pumpAndSettle();
    expect(find.text('Ab1234'), findsNothing);
    expect(find.text('Bc1234'), findsNothing);
  });

  testWidgets('waits for a video frame and exposes live connection details', (
    tester,
  ) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform_views,
      (_) async => null,
    );
    final port = FakeNativePort();
    await start(tester, port);
    const connected = {
      'sessionId': '42',
      'state': 'connected',
      'label': 'Demo PC',
      'view': true,
      'control': false,
      'transport': 'quic',
      'rtt': 24.0,
    };
    port.publish({'controller': connected});
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    final view = find.byType(RemoteViewport);
    final viewport = tester.element(view);
    expect(find.text('Waiting for remote video…'), findsWidgets);
    expect(find.byTooltip('Keyboard'), findsNothing);

    port.publish({
      'controller': {
        ...connected,
        'videoReady': true,
        'width': 1280,
        'height': 720,
        'decodeFps': 29.5,
      },
    });
    await tester.pumpAndSettle();
    expect(tester.element(view), same(viewport));
    expect(find.text('View only'), findsOneWidget);
    expect(find.text('Waiting for remote video…'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('remote-connection-details')));
    await tester.pumpAndSettle();
    expect(find.text('Direct (QUIC)'), findsOneWidget);
    expect(find.text('1280 × 720'), findsOneWidget);
    expect(find.text('30 fps'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'floating session tools stay off the layout and respect revocation',
    (tester) async {
      tester.view.physicalSize = const Size(320, 680);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        (_) async => null,
      );
      final port = FakeNativePort();
      await start(tester, port);
      const connected = {
        'sessionId': '44',
        'state': 'connected',
        'view': true,
        'control': true,
        'videoReady': true,
        'touchMode': 'direct',
      };
      port.publish({'controller': connected});
      await tester.pumpAndSettle();

      // No persistent control bar: the compact floating entry is the only chrome.
      expect(find.byTooltip('Keyboard'), findsNothing);
      expect(find.byTooltip('Show session tools'), findsOneWidget);

      await tester.tap(find.byTooltip('Show session tools'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Keyboard'), findsOneWidget);

      // The panel collapses from its own header without touching the canvas.
      await tester.tap(
        find.descendant(
          of: find.byType(SessionToolsPanel),
          matching: find.byTooltip('Hide session tools'),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('Keyboard'), findsNothing);
      await tester.tap(find.byTooltip('Show session tools'));
      await tester.pumpAndSettle();

      // Mode toggles get the panel out of the way: the mouse bar must not stay
      // covered by the overlay.
      await tester.tap(find.byTooltip('Mouse bar'));
      await tester.pumpAndSettle();
      expect(find.byType(SessionToolsPanel), findsNothing);
      expect(port.calls.last.$1, 'mouseBar');
      expect(port.calls.last.$2, {'sessionId': '44', 'visible': true});

      await tester.tap(find.byTooltip('Show session tools'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Direct touch'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ChoiceChip, 'Trackpad'));
      await tester.pumpAndSettle();
      expect(find.byType(SessionToolsPanel), findsNothing);
      expect(port.calls.last.$1, 'touchMode');
      expect(port.calls.last.$2, {'value': 'trackpad', 'sessionId': '44'});

      // The pointer section stays armed for the next panel open.
      await tester.tap(find.byTooltip('Show session tools'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Right click'));
      await tester.pumpAndSettle();
      expect(port.calls.last.$1, 'mouseClick');
      expect(port.calls.last.$2, {'sessionId': '44', 'button': 2});
      await tester.tap(find.byTooltip('Scroll up'));
      await tester.pumpAndSettle();
      expect(port.calls.last.$1, 'mouseScroll');
      expect(port.calls.last.$2, {'sessionId': '44', 'direction': 1});

      await tester.tap(find.byTooltip('Quick keys'));
      await tester.pumpAndSettle();
      expect(find.byType(SessionToolsPanel), findsNothing);
      await tester.tap(find.widgetWithText(FilterChip, 'Ctrl'));
      await tester.tap(find.widgetWithText(ActionChip, 'Tab'));
      await tester.pumpAndSettle();
      expect(port.calls.last.$1, 'keyCombo');
      expect(port.calls.last.$2, {
        'sessionId': '44',
        'codes': [0xe0, 0x2b],
      });
      await tester.tap(find.byKey(const ValueKey('session-sheet-close')));
      await tester.pumpAndSettle();
      expect(find.byType(SessionToolsPanel), findsNothing);

      await tester.tap(find.byTooltip('Show session tools'));
      await tester.pumpAndSettle();
      port.publish({
        'controller': {...connected, 'control': false},
      });
      await tester.pumpAndSettle();
      expect(find.byTooltip('Keyboard'), findsNothing);
      expect(find.widgetWithText(FilterChip, 'Ctrl'), findsNothing);
      expect(find.text('View only'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'tools expose disconnect and leaving the session restores orientation',
    (tester) async {
      tester.view.physicalSize = const Size(360, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        (_) async => null,
      );
      final platformCalls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          platformCalls.add(call);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      List<MethodCall> orientationCalls() => platformCalls
          .where(
            (call) => call.method == 'SystemChrome.setPreferredOrientations',
          )
          .toList();
      final port = FakeNativePort();
      await start(tester, port);
      port.publish({
        'controller': {
          'sessionId': '66',
          'state': 'connected',
          'view': true,
          'control': true,
          'videoReady': true,
          'touchMode': 'direct',
        },
      });
      await tester.pumpAndSettle();
      expect(orientationCalls().last.arguments, [
        'DeviceOrientation.landscapeLeft',
        'DeviceOrientation.landscapeRight',
      ]);

      await tester.tap(find.byTooltip('Show session tools'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Disconnect'), findsOneWidget);
      await tester.tap(find.byTooltip('Disconnect'));
      await tester.pumpAndSettle();
      expect(find.byType(SessionToolsPanel), findsNothing);
      expect(find.text('Disconnect the remote session?'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(find.byType(RemoteSessionPage), findsOneWidget);
      expect(port.calls.any((call) => call.$1 == 'disconnect'), isFalse);

      await tester.tap(find.byTooltip('Show session tools'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Disconnect'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Disconnect'));
      await tester.pumpAndSettle();
      expect(port.calls.last.$1, 'disconnect');
      expect(orientationCalls().last.arguments, <String>[]);
      expect(find.byType(RemoteSessionPage, skipOffstage: false), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'keyboard send clears the mirror and shows confirmation feedback',
    (tester) async {
      tester.view.physicalSize = const Size(360, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform_views,
        (_) async => null,
      );
      final port = FakeNativePort();
      await start(tester, port);
      port.publish({
        'controller': {
          'sessionId': '77',
          'state': 'connected',
          'view': true,
          'control': true,
          'videoReady': true,
          'touchMode': 'direct',
        },
      });
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Show session tools'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Keyboard'));
      await tester.pumpAndSettle();
      expect(find.byType(SessionToolsPanel), findsNothing);

      final field = find.byType(TextField);
      await tester.enterText(field, 'hello');
      await tester.pumpAndSettle();
      expect(
        port.calls.any(
          (call) =>
              call.$1 == 'keyboard' && (call.$2 as Map)['text'] == 'hello',
        ),
        isTrue,
      );

      await tester.tap(find.widgetWithText(FilledButton, 'Send'));
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
      expect(find.text('Sent to remote'), findsOneWidget);
      expect(port.calls.last.$1, 'keyCombo');
      expect(port.calls.last.$2, {
        'sessionId': '77',
        'codes': [0x28],
      });
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'iOS settings have controller controls and update stored appearance and locale',
    (tester) async {
      final port = FakeNativePort(platform: 'ios');
      final app = await start(tester, port);
      expect(find.text('Share'), findsNothing);
      expect(
        tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
        ThemeMode.system,
      );
      await tester.tap(find.text('Me'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      expect(find.text('Signaling & network'), findsOneWidget);
      expect(
        find.text('Privacy & permissions', skipOffstage: false),
        findsNothing,
      );
      expect(
        find.text('Host video quality', skipOffstage: false),
        findsNothing,
      );
      await tester.tap(find.byType(AppearancePicker));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dark').last);
      await tester.pumpAndSettle();
      await app.setLanguage('ja');
      await tester.pumpAndSettle();
      expect(find.text('設定'), findsOneWidget);
      expect(port.state['theme'], 'dark');
      expect(port.state['language'], 'ja');
      expect(
        tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
        ThemeMode.dark,
      );
      final restarted = NyaApp(port: port);
      addTearDown(restarted.dispose);
      await restarted.init();
      expect(restarted.theme, 'dark');
      expect(restarted.language, 'ja');
    },
  );

  test('resolves the four supported locales', () {
    for (final (preference, label) in [
      ('en', 'Settings'),
      ('zh-Hans', '设置'),
      ('zh-Hant', '設定'),
      ('ja', '設定'),
    ]) {
      final locale = NyaStrings.localeFor(preference)!;
      expect(NyaStrings(locale).language, preference);
      expect(NyaStrings(locale).text('settings'), label);
      expect(
        NyaStrings(locale).text('captureExplanation'),
        isNot('captureExplanation'),
      );
    }
    expect(
      NyaStrings.resolveLocales([
        const Locale('zh', 'HK'),
      ], NyaStrings.supported),
      NyaStrings.localeFor('zh-Hant'),
    );
  });
}
