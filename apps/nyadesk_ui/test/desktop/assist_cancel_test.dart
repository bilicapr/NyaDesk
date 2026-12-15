import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/app/app_state.dart';
import 'package:nyadesk_ui/desktop/app/theme.dart';
import 'package:nyadesk_ui/desktop/data/favorites.dart';
import 'package:nyadesk_ui/desktop/ipc/net_client.dart';
import 'package:nyadesk_ui/desktop/pages/assist_page.dart';

const String _peer = 'ABCDE1234';

class _Daemon {
  final events = StreamController<DaemonEvent>.broadcast(sync: true);
  final closed = StreamController<Object>.broadcast(sync: true);
  final calls = <String>[];
  final closeIds = <Object?>[];
  Completer<Map<String, dynamic>>? connectGate;
  final info = <String, dynamic>{
    'server_connected': true,
    'device_id': 'UJXPZEQB4',
    'code': '170396',
    'pairing_mode': 'temporary',
    'allow_connections': true,
  };

  Future<DaemonLink> connect() async => DaemonLink(
    helloResult: const {'server_connected': true},
    events: events.stream,
    closed: closed.stream,
    videoFrames: const Stream.empty(),
    sendInput: (_) async {},
    close: () async {},
    call: (method, params) async {
      calls.add(method);
      if (method == 'device.info') return Map<String, dynamic>.from(info);
      if (method == 'settings.update') {
        info.addAll(params);
        return <String, dynamic>{};
      }
      if (method == 'session.connect') {
        final gate = connectGate;
        if (gate != null) {
          final result = await gate.future;
          return Map<String, dynamic>.from(result);
        }
        return <String, dynamic>{'session_id': '7'};
      }
      if (method == 'session.close') {
        closeIds.add(params['session_id']);
        return <String, dynamic>{};
      }
      return <String, dynamic>{};
    },
  );
}

class _MemoryFavorites extends FavoriteStore {
  _MemoryFavorites() : super(path: 'C:/nonexistent/favorites-test.json');
  final List<FavoriteDevice> items = [];

  @override
  Future<List<FavoriteDevice>> load() async => List.of(items);

  @override
  Future<void> save(List<FavoriteDevice> devices) async {
    items
      ..clear()
      ..addAll(devices);
  }
}

class _MemoryRecent extends RecentStore {
  _MemoryRecent({this.failAdd = false})
    : super(path: 'C:/nonexistent/recent-test.json');
  final bool failAdd;
  final List<String> ids = [];

  @override
  Future<List<String>> load() async => List.of(ids);

  @override
  Future<List<String>> add(String id) async {
    if (failAdd) throw StateError('disk full');
    ids
      ..remove(id)
      ..insert(0, id);
    return List.of(ids);
  }

  @override
  Future<void> clear() async => ids.clear();
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 120));
  }
}

class _Harness {
  _Harness(this.daemon, this.controller);
  final _Daemon daemon;
  final AppController controller;
}

Future<_Harness> _pump(WidgetTester tester, _Daemon daemon, {bool failRecent = false}) async {
  tester.view.physicalSize = const Size(1280, 1100);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  final favorites = _MemoryFavorites();
  final recent = _MemoryRecent(failAdd: failRecent);
  final controller = AppController.forTesting(daemon.connect);
  await controller.start();
  await tester.pumpWidget(
    MaterialApp(
      theme: NyaTheme.build(),
      home: Scaffold(
        body: AssistPage(
          controller: controller,
          favorites: favorites,
          recent: recent,
          onOpenSettings: () {},
        ),
      ),
    ),
  );
  await _settle(tester);
  return _Harness(daemon, controller);
}

Future<void> _finish(WidgetTester tester, _Harness h) async {
  await tester.pumpWidget(const SizedBox());
  h.controller.dispose();
  await tester.pump();
}

void main() {
  testWidgets('F-29 Cancel is enabled while connecting and closes the pending session', (
    tester,
  ) async {
    final daemon = _Daemon()..connectGate = Completer<Map<String, dynamic>>();
    final h = await _pump(tester, daemon);

    await tester.enterText(find.byKey(const Key('assist-partner-id')), _peer);
    await tester.tap(find.byKey(const Key('assist-connect-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(daemon.calls.where((m) => m == 'session.connect'), hasLength(1));

    // While session.connect is still in flight the button must be a usable
    // Cancel, not a disabled button.
    final button = find.byKey(const Key('assist-connect-button'));
    final widget = tester.widget<OutlinedButton>(button);
    expect(widget.onPressed, isNotNull);
    expect(find.descendant(of: button, matching: find.text('Cancel')), findsOneWidget);

    await tester.tap(button);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(daemon.closeIds, isEmpty, reason: 'the id has not arrived yet');

    daemon.connectGate!.complete(<String, dynamic>{'session_id': 'late'});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(daemon.closeIds, ['late']);
    expect(
      find.descendant(of: button, matching: find.text('Connect')),
      findsOneWidget,
    );
    expect(find.textContaining('Connection cancelled'), findsOneWidget);
    await _finish(tester, h);
  });

  testWidgets('F-29 Enter while busy does not start a second connect', (tester) async {
    final daemon = _Daemon()..connectGate = Completer<Map<String, dynamic>>();
    final h = await _pump(tester, daemon);

    final field = find.byKey(const Key('assist-partner-id'));
    await tester.enterText(field, _peer);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(daemon.calls.where((m) => m == 'session.connect'), hasLength(1));

    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.tap(find.byKey(const Key('assist-connect-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(
      daemon.calls.where((m) => m == 'session.connect'),
      hasLength(1),
      reason: 'another Enter while connecting is not a new session',
    );
    daemon.connectGate!.complete(<String, dynamic>{'session_id': 'late2'});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await _finish(tester, h);
  });

  testWidgets('P3 a failed recent-history write is reported, not an unhandled error', (
    tester,
  ) async {
    final daemon = _Daemon();
    final h = await _pump(tester, daemon, failRecent: true);

    await tester.enterText(find.byKey(const Key('assist-partner-id')), _peer);
    await tester.tap(find.byKey(const Key('assist-connect-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.textContaining('Request sent, waiting for approval'), findsOneWidget);
    expect(find.textContaining('recent history was not saved'), findsOneWidget);
    await _finish(tester, h);
  });
}