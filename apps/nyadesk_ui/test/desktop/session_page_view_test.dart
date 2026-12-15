import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/app/app_state.dart';
import 'package:nyadesk_ui/desktop/app/theme.dart';
import 'package:nyadesk_ui/desktop/ipc/net_client.dart';
import 'package:nyadesk_ui/desktop/pages/session_page.dart';
import 'package:nyadesk_ui/desktop/win/shell_window.dart';

final class _Clipboard implements ClipboardIo {
  String? text;
  @override
  Future<String?> readText() async => text;
  @override
  Future<void> writeText(String value) async => text = value;
}

final class _Daemon {
  final events = StreamController<DaemonEvent>.broadcast(sync: true);
  final closed = StreamController<Object>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];
  final inputs = <Map<String, dynamic>>[];
  bool failStopSharing = false;

  void emit(String method, Map<String, dynamic> params) =>
      events.add(DaemonEvent(method, params));

  List<Map<String, dynamic>> callsTo(String method) => [
    for (final call in calls)
      if (call.$1 == method) call.$2,
  ];

  Future<DaemonLink> connect() async => DaemonLink(
    helloResult: const {'server_connected': true},
    events: events.stream,
    closed: closed.stream,
    videoFrames: const Stream.empty(),
    sendInput: (event) async => inputs.add(event),
    close: () async {},
    call: (method, params) async {
      calls.add((method, Map<String, dynamic>.from(params)));
      if (method == 'device.info') {
        return <String, dynamic>{
          'server_connected': true,
          'device_id': '123456789',
          'name': 'This PC',
          'allow_connections': true,
        };
      }
      if (method == 'session.stop_sharing' && failStopSharing) {
        throw const DaemonFault(
          'SIGNAL_REJECTED',
          'stop refused',
          'session.stop_sharing',
        );
      }
      return <String, dynamic>{};
    },
  );
}

Future<(_Daemon, AppController)> _pump(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1280, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final daemon = _Daemon();
  final controller = AppController.forTesting(
    daemon.connect,
    clipboard: _Clipboard(),
  );
  await controller.start();
  await tester.pumpWidget(
    MaterialApp(
      theme: NyaTheme.build(),
      home: Scaffold(
        body: AnimatedBuilder(
          animation: controller,
          builder: (_, _) => SessionPage(
            controller: controller,
            window: const NoopShellWindow(),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return (daemon, controller);
}

void main() {
  testWidgets('F-03/F-37 a host session is a sharing view and ends through stop_sharing', (
    tester,
  ) async {
    final (daemon, controller) = await _pump(tester);
    daemon.emit('session.state', <String, dynamic>{
      'session_id': 'h',
      'role': 'host',
      'state': 'connected',
      'from_name': 'Laptop',
      'from_platform': 'windows',
    });
    await tester.pump();
    expect(find.byKey(const Key('host-sharing-view')), findsOneWidget);
    expect(find.textContaining('Screen is being shared'), findsOneWidget);
    expect(find.textContaining('Laptop'), findsWidgets);
    expect(find.text('Stop sharing'), findsWidgets);

    await tester.tap(find.text('Stop sharing').first);
    await tester.pump();
    await tester.pump();
    expect(daemon.callsTo('session.stop_sharing').single['session_id'], 'h');
    expect(daemon.callsTo('session.close'), isEmpty);
    expect(controller.hasSession, isFalse);
    expect(find.byKey(const Key('host-sharing-view')), findsNothing);

    // A refused stop still clears the local view and shows why.
    daemon.emit('session.state', <String, dynamic>{
      'session_id': 'h2',
      'role': 'host',
      'state': 'connected',
    });
    await tester.pump();
    daemon.failStopSharing = true;
    await tester.tap(find.text('Stop sharing').first);
    await tester.pump();
    await tester.pump();
    expect(daemon.callsTo('session.stop_sharing').last['session_id'], 'h2');
    expect(controller.hasSession, isFalse);
    expect(find.byKey(const Key('host-sharing-view')), findsNothing);
    expect(find.textContaining('Could not end the session cleanly'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('F-15 revoked control switches the controller page to view-only and back', (
    tester,
  ) async {
    final (daemon, controller) = await _pump(tester);
    daemon.emit('session.state', <String, dynamic>{
      'session_id': 'u',
      'role': 'ui',
      'state': 'connected',
    });
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('host-sharing-view')), findsNothing);
    expect(find.text('View only'), findsNothing);

    daemon.emit('session.permission', <String, dynamic>{
      'session_id': 'u',
      'view': true,
      'control': false,
    });
    await tester.pump();
    await tester.pump();
    expect(find.text('View only'), findsOneWidget);
    // Input is also refused at the controller gate while control is revoked.
    await controller.sendInput(<String, dynamic>{'kind': 'key'});
    expect(daemon.inputs, isEmpty);

    daemon.emit('session.control', <String, dynamic>{'action': 'control_revoked'});
    await tester.pump();
    expect(find.text('View only'), findsOneWidget);

    daemon.emit('session.permission', <String, dynamic>{
      'session_id': 'u',
      'view': false,
      'control': false,
    });
    await tester.pump();
    await tester.pump();
    expect(find.text('View only'), findsNothing);
    expect(controller.canView, isFalse);

    daemon.emit('session.permission', <String, dynamic>{
      'session_id': 'u',
      'view': true,
      'control': true,
    });
    await tester.pump();
    await tester.pump();
    expect(find.text('View only'), findsNothing);
    expect(controller.canControl, isTrue);
    await controller.sendInput(<String, dynamic>{'kind': 'key'});
    expect(daemon.inputs, hasLength(1));
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('F-40 a stats tick repaints the latency metric without a global notify', (
    tester,
  ) async {
    final (daemon, controller) = await _pump(tester);
    daemon.emit('session.state', <String, dynamic>{
      'session_id': 'u',
      'role': 'ui',
      'state': 'connected',
    });
    await tester.pump();
    await tester.pump();
    expect(find.text('42ms'), findsNothing);
    var globalNotifies = 0;
    controller.addListener(() => globalNotifies++);
    daemon.emit('session.stats', <String, dynamic>{
      'session_id': 'u',
      'rtt_ms': 42,
    });
    await tester.pump();
    expect(globalNotifies, 0);
    expect(find.text('42ms'), findsOneWidget);
    daemon.emit('session.stats', <String, dynamic>{
      'session_id': 'u',
      'rtt_ms': 43,
    });
    await tester.pump();
    expect(find.text('43ms'), findsOneWidget);
    expect(find.text('42ms'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
    await tester.pump(const Duration(seconds: 6));
  });
}