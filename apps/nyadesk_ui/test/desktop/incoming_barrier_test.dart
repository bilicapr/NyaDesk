import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/app/app_state.dart';
import 'package:nyadesk_ui/desktop/app/shell.dart';
import 'package:nyadesk_ui/desktop/app/theme.dart';
import 'package:nyadesk_ui/desktop/ipc/net_client.dart';

class _Daemon {
  final events = StreamController<DaemonEvent>.broadcast(sync: true);
  final closed = StreamController<Object>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];
  Completer<Map<String, dynamic>>? acceptGate;
  bool failReject = false;

  List<Map<String, dynamic>> callsTo(String method) => [
    for (final call in calls)
      if (call.$1 == method) call.$2,
  ];

  Future<DaemonLink> connect() async => DaemonLink(
    helloResult: const {'server_connected': true},
    events: events.stream,
    closed: closed.stream,
    videoFrames: const Stream.empty(),
    sendInput: (_) async {},
    close: () async {},
    call: (method, params) async {
      calls.add((method, Map<String, dynamic>.from(params)));
      if (method == 'device.info') {
        return <String, dynamic>{'server_connected': true, 'device_id': '1'};
      }
      if (method == 'session.accept') {
        final gate = acceptGate;
        if (gate != null) return gate.future;
        return <String, dynamic>{};
      }
      if (method == 'session.reject') {
        if (failReject) {
          throw const DaemonFault('SIGNAL_REJECTED', 'reject refused', 'session.reject');
        }
        return <String, dynamic>{};
      }
      return <String, dynamic>{};
    },
  );
}

const Map<String, dynamic> _request = <String, dynamic>{
  'session_id': '5',
  'from_device_id': '777',
  'from_name': 'Desk',
  'from_platform': 'windows',
  'from_public_ip': '203.0.113.9',
  'allow_control': true,
};

Future<(_Daemon, AppController)> _pump(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1000, 900);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final daemon = _Daemon();
  final controller = AppController.forTesting(daemon.connect);
  await controller.start();
  daemon.events.add(DaemonEvent('session.incoming', Map<String, dynamic>.from(_request)));
  await tester.pumpWidget(
    MaterialApp(
      theme: NyaTheme.build(),
      home: Scaffold(
        body: IncomingApprovalBarrier(
          controller: controller,
          incoming: Map<String, dynamic>.from(_request),
        ),
      ),
    ),
  );
  await tester.pump();
  return (daemon, controller);
}

void main() {
  testWidgets('F-02 incoming shows from_* fields and accept grants view+control once', (
    tester,
  ) async {
    final (daemon, controller) = await _pump(tester);
    expect(find.text('Desk'), findsOneWidget);
    expect(find.textContaining('777'), findsOneWidget);
    expect(find.textContaining('windows'), findsOneWidget);
    expect(find.textContaining('203.0.113.9'), findsOneWidget);

    daemon.acceptGate = Completer<Map<String, dynamic>>();
    final accept = find.byKey(const Key('incoming-accept-control'));
    await tester.tap(accept);
    await tester.pump();
    expect(daemon.callsTo('session.accept'), hasLength(1));
    // While the RPC is in flight every decision button is disabled.
    expect(tester.widget<FilledButton>(accept).onPressed, isNull);
    expect(
      tester.widget<OutlinedButton>(find.byKey(const Key('incoming-reject'))).onPressed,
      isNull,
    );
    await tester.tap(accept, warnIfMissed: false);
    await tester.pump();
    expect(daemon.callsTo('session.accept'), hasLength(1));

    daemon.acceptGate!.complete(<String, dynamic>{});
    await tester.pump();
    await tester.pump();
    final accepted = daemon.callsTo('session.accept').single;
    expect(accepted['session_id'], '5');
    expect(accepted['allow'], <String, dynamic>{'view': true, 'control': true});
    expect(controller.incoming, isNull);
    expect(tester.widget<FilledButton>(accept).onPressed, isNotNull);
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('F-02 view-only approval withholds control', (tester) async {
    final (daemon, controller) = await _pump(tester);
    await tester.tap(find.byKey(const Key('incoming-accept-view')));
    await tester.pump();
    await tester.pump();
    final accepted = daemon.callsTo('session.accept').single;
    expect(accepted['allow'], <String, dynamic>{'view': true, 'control': false});
    expect(controller.incoming, isNull);
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('F-02 a failed reject is shown and the request stays visible', (
    tester,
  ) async {
    final (daemon, controller) = await _pump(tester);
    daemon.failReject = true;
    final reject = find.byKey(const Key('incoming-reject'));
    await tester.tap(reject);
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Could not answer the request'), findsOneWidget);
    expect(find.textContaining('reject refused'), findsOneWidget);
    expect(controller.incoming?['session_id'], '5');
    expect(tester.widget<OutlinedButton>(reject).onPressed, isNotNull);

    daemon.failReject = false;
    await tester.tap(reject);
    await tester.pump();
    await tester.pump();
    expect(controller.incoming, isNull);
    expect(daemon.callsTo('session.reject'), hasLength(2));
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
    await tester.pump(const Duration(seconds: 6));
  });
}