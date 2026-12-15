import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/app/app_state.dart';
import 'package:nyadesk_ui/desktop/ipc/net_client.dart';

/// In-memory daemon double: records RPCs and injected input, and lets a test
/// hold a call open or make it fail.
final class _FakeDaemon {
  final events = StreamController<DaemonEvent>.broadcast(sync: true);
  final closed = StreamController<Object>.broadcast(sync: true);
  final calls = <(String, Map<String, dynamic>)>[];
  final inputs = <Map<String, dynamic>>[];
  Completer<Map<String, dynamic>>? connectGate;
  Completer<Map<String, dynamic>>? closeGate;
  bool failClose = false;
  bool failReject = false;
  bool failSettings = false;
  bool failStopSharing = false;
  Map<String, dynamic> info = <String, dynamic>{
    'server_connected': true,
    'device_id': '123456789',
    'code': '482 913',
    'pairing_mode': 'temporary',
    'allow_connections': true,
  };

  void emit(String method, Map<String, dynamic> params) =>
      events.add(DaemonEvent(method, params));

  List<Map<String, dynamic>> callsTo(String method) => [
    for (final call in calls)
      if (call.$1 == method) call.$2,
  ];

  Future<DaemonLink> connect() async => DaemonLink(
    helloResult: const <String, dynamic>{'server_connected': true},
    events: events.stream,
    closed: closed.stream,
    videoFrames: const Stream.empty(),
    sendInput: (event) async => inputs.add(event),
    close: () async {},
    call: (method, params) async {
      calls.add((method, Map<String, dynamic>.from(params)));
      switch (method) {
        case 'device.info':
          return Map<String, dynamic>.from(info);
        case 'session.connect':
          final gate = connectGate;
          if (gate != null) {
            final result = await gate.future;
            return Map<String, dynamic>.from(result);
          }
          return <String, dynamic>{'session_id': '9'};
        case 'session.close':
          final gate = closeGate;
          if (gate != null) return gate.future;
          if (failClose) {
            throw const DaemonFault(
              'SIGNAL_REJECTED',
              'close refused',
              'session.close',
            );
          }
          return <String, dynamic>{};
        case 'session.stop_sharing':
          if (failStopSharing) {
            throw const DaemonFault(
              'SIGNAL_REJECTED',
              'stop refused',
              'session.stop_sharing',
            );
          }
          return <String, dynamic>{};
        case 'session.reject':
          if (failReject) {
            throw const DaemonFault(
              'SIGNAL_REJECTED',
              'reject refused',
              'session.reject',
            );
          }
          return <String, dynamic>{};
        case 'settings.update':
          if (failSettings) {
            throw const DaemonFault(
              'SIGNAL_REJECTED',
              'settings refused',
              'settings.update',
            );
          }
          info.addAll(params);
          return Map<String, dynamic>.from(info);
      }
      return <String, dynamic>{};
    },
  );
}

final class _Clipboard implements ClipboardIo {
  String? text;
  final writes = <String>[];

  @override
  Future<String?> readText() async => text;

  @override
  Future<void> writeText(String value) async {
    text = value;
    writes.add(value);
  }
}

Future<AppController> _start(_FakeDaemon daemon, {ClipboardIo? clipboard}) async {
  final controller = AppController.forTesting(daemon.connect, clipboard: clipboard);
  await controller.start();
  return controller;
}

void main() {
  test('F-02 accept sends allow view+control and ignores a request already answered', () async {
    final daemon = _FakeDaemon();
    final controller = await _start(daemon);
    addTearDown(controller.dispose);

    // The daemon names the requester `from_*`; the old code read name/device_id.
    daemon.emit('session.incoming', <String, dynamic>{
      'session_id': '5',
      'from_device_id': '777',
      'from_name': 'Desk',
      'from_platform': 'windows',
      'allow_control': true,
    });
    expect(controller.incoming?['session_id'], '5');

    await controller.accept();
    final accepted = daemon.callsTo('session.accept').last;
    expect(accepted['session_id'], '5');
    expect(accepted['allow'], <String, dynamic>{'view': true, 'control': true});
    expect(accepted['view'], isNull, reason: 'Go only reads allow.{view,control}');
    expect(controller.incoming, isNull);

    // A late duplicate of the already-approved request must not pop the dialog
    // back up while the approval is still travelling to the other side.
    daemon.emit('session.incoming', <String, dynamic>{
      'session_id': '5',
      'from_name': 'Desk',
    });
    expect(controller.incoming, isNull);

    // View-only approval never grants control.
    daemon.emit('session.incoming', <String, dynamic>{
      'session_id': '7',
      'from_name': 'Other',
    });
    await controller.accept(allowControl: false);
    expect(daemon.callsTo('session.accept').last['allow'], <String, dynamic>{
      'view': true,
      'control': false,
    });
  });

  test('F-02 a failed reject surfaces the RPC error and keeps the request', () async {
    final daemon = _FakeDaemon();
    final controller = await _start(daemon);
    addTearDown(controller.dispose);

    daemon.emit('session.incoming', <String, dynamic>{
      'session_id': '6',
      'from_name': 'Other',
    });
    daemon.failReject = true;
    await expectLater(
      controller.reject(),
      throwsA(isA<DaemonFault>().having((e) => e.code, 'code', 'SIGNAL_REJECTED')),
    );
    expect(controller.incoming?['session_id'], '6');
    expect(controller.incoming?['from_name'], 'Other');

    daemon.failReject = false;
    await controller.reject();
    expect(controller.incoming, isNull);
    expect(daemon.callsTo('session.reject').last['session_id'], '6');
  });

  test('F-03 host hang-up uses stop_sharing and clears local state even on failure', () async {
    final daemon = _FakeDaemon();
    final controller = await _start(daemon);
    addTearDown(controller.dispose);

    daemon.emit('session.state', <String, dynamic>{
      'session_id': 'h',
      'role': 'host',
      'state': 'connected',
    });
    expect(controller.isHostSession, isTrue);
    await controller.hangUp();
    expect(daemon.callsTo('session.stop_sharing').single['session_id'], 'h');
    expect(daemon.callsTo('session.close'), isEmpty);
    expect(controller.hasSession, isFalse);

    // A failing stop_sharing must still end the local view (the page used to
    // leave an unhandled error and keep the dead session on screen).
    daemon.emit('session.state', <String, dynamic>{
      'session_id': 'h2',
      'role': 'host',
      'state': 'connected',
    });
    daemon.failStopSharing = true;
    await expectLater(controller.hangUp(), throwsA(isA<DaemonFault>()));
    expect(daemon.callsTo('session.stop_sharing').last['session_id'], 'h2');
    expect(controller.hasSession, isFalse);
    expect(controller.isHostSession, isFalse);
  });

  test('F-37 controller hang-up uses session.close and clears local state on failure', () async {
    final daemon = _FakeDaemon();
    final controller = await _start(daemon);
    addTearDown(controller.dispose);

    daemon.emit('session.state', <String, dynamic>{
      'session_id': 'u',
      'role': 'ui',
      'state': 'connected',
    });
    daemon.failClose = true;
    await expectLater(controller.hangUp(), throwsA(isA<DaemonFault>()));
    expect(daemon.callsTo('session.close').last['session_id'], 'u');
    expect(controller.sessionId, isNull);
    expect(controller.hasSession, isFalse);
  });

  test('F-15 permission events revoke control/input and a stale-id event is ignored', () async {
    final daemon = _FakeDaemon();
    final controller = await _start(daemon);
    addTearDown(controller.dispose);

    daemon.emit('session.state', <String, dynamic>{
      'session_id': 's',
      'role': 'ui',
      'state': 'connected',
    });
    expect(controller.canControl, isTrue);
    await controller.sendInput(<String, dynamic>{'kind': 'key'});
    expect(daemon.inputs, hasLength(1));

    daemon.emit('session.permission', <String, dynamic>{
      'session_id': 's',
      'view': true,
      'control': false,
    });
    expect(controller.canView, isTrue);
    expect(controller.controlAllowed, isFalse);
    expect(controller.canControl, isFalse);
    await controller.sendInput(<String, dynamic>{'kind': 'key'});
    expect(daemon.inputs, hasLength(1), reason: 'revoked control drops input');

    daemon.emit('session.control', <String, dynamic>{'action': 'control_revoked'});
    expect(controller.canControl, isFalse);

    // An event for another session must not touch this one.
    daemon.emit('session.permission', <String, dynamic>{
      'session_id': 'other',
      'view': false,
      'control': false,
    });
    expect(controller.canView, isTrue);

    // The daemon restores only view: still no control.
    daemon.emit('session.permission', <String, dynamic>{
      'session_id': 's',
      'view': true,
      'control': false,
    });
    expect(controller.canControl, isFalse);

    daemon.emit('session.permission', <String, dynamic>{
      'session_id': 's',
      'view': true,
      'control': true,
    });
    expect(controller.canControl, isTrue);
    await controller.sendInput(<String, dynamic>{'kind': 'key'});
    expect(daemon.inputs, hasLength(2));

    daemon.emit('session.permission', <String, dynamic>{
      'session_id': 's',
      'view': false,
      'control': true,
    });
    expect(controller.canView, isFalse);
    expect(controller.canControl, isFalse);
  });

  test('F-37 each new session starts from factory quality and re-announces clipboard state', () async {
    final daemon = _FakeDaemon();
    final clipboard = _Clipboard()..text = 'local';
    final controller = await _start(daemon, clipboard: clipboard);
    addTearDown(controller.dispose);

    daemon.emit('session.state', <String, dynamic>{
      'session_id': 'a',
      'role': 'ui',
      'state': 'connected',
    });
    controller.noteQuality(fps: 24, bitrateKbps: 2000, resolution: '720p', codec: 'vp9');
    expect(controller.requestedFps, 24);

    daemon.emit('session.state', <String, dynamic>{
      'session_id': 'a',
      'role': 'ui',
      'state': 'ended',
    });
    expect(controller.requestedFps, isNull);
    expect(controller.requestedBitrate, isNull);
    expect(controller.requestedResolution, isNull);
    expect(controller.requestedCodec, isNull);

    daemon.calls.clear();
    daemon.emit('session.state', <String, dynamic>{
      'session_id': 'b',
      'role': 'ui',
      'state': 'connected',
    });
    expect(controller.requestedFps, isNull);
    expect(controller.requestedCodec, isNull);
    expect(controller.clipboardSyncEnabled, isTrue);
    expect(
      daemon.callsTo('session.control').any(
        (p) => p['action'] == 'clipboard_sync' && p['enabled'] == true,
      ),
      isTrue,
    );
  });

  test('F-14 cancel of an in-flight connect closes the session once its id arrives', () async {
    final daemon = _FakeDaemon()..connectGate = Completer<Map<String, dynamic>>();
    final controller = await _start(daemon);
    addTearDown(controller.dispose);

    final pending = controller.connectTo(deviceId: '999');
    await Future<void>.delayed(Duration.zero);
    await controller.cancelConnect();
    daemon.connectGate!.complete(<String, dynamic>{'session_id': 'late'});
    expect(await pending, isFalse);
    expect(daemon.callsTo('session.close').single['session_id'], 'late');
    expect(controller.awaitingOutboundApproval, isFalse);
  });

  testWidgets('F-14 clipboard sync announces, uploads local changes, applies remote text and stops on revoke', (
    tester,
  ) async {
    final daemon = _FakeDaemon();
    final clipboard = _Clipboard()..text = 'seed';
    final controller = await _start(daemon, clipboard: clipboard);
    var disposed = false;
    addTearDown(() {
      if (!disposed) controller.dispose();
    });

    daemon.emit('session.state', <String, dynamic>{
      'session_id': 's',
      'role': 'ui',
      'state': 'connected',
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 10));
    expect(controller.clipboardSyncEnabled, isTrue);
    final controls = daemon.callsTo('session.control');
    expect(
      controls.any((p) => p['action'] == 'clipboard_sync' && p['enabled'] == true),
      isTrue,
      reason: 'enabling must be announced to the host daemon',
    );

    // The existing clipboard is the baseline, not something to upload.
    await tester.pump(const Duration(milliseconds: 600));
    expect(
      daemon.callsTo('session.control').where((p) => p['action'] == 'clipboard'),
      isEmpty,
    );

    clipboard.text = 'controller copy';
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump(const Duration(milliseconds: 10));
    expect(
      daemon.callsTo('session.control').any(
        (p) => p['action'] == 'clipboard' && p['text'] == 'controller copy',
      ),
      isTrue,
    );

    daemon.emit('session.control', <String, dynamic>{
      'action': 'clipboard',
      'text': 'from host',
    });
    await tester.pump();
    expect(clipboard.writes, contains('from host'));
    final sentBefore = daemon.callsTo('session.control')
        .where((p) => p['action'] == 'clipboard')
        .length;
    // The remote text written locally must not be echoed back upstream.
    await tester.pump(const Duration(milliseconds: 1100));
    expect(
      daemon.callsTo('session.control')
          .where((p) => p['action'] == 'clipboard')
          .length,
      sentBefore,
    );

    daemon.emit('session.permission', <String, dynamic>{
      'session_id': 's',
      'view': true,
      'control': false,
    });
    clipboard.text = 'after revoke';
    await tester.pump(const Duration(milliseconds: 1200));
    expect(
      daemon.callsTo('session.control')
          .where((p) => p['action'] == 'clipboard')
          .length,
      sentBefore,
      reason: 'view-only sessions must not upload the clipboard',
    );
    // A remote clipboard body is also ignored without control permission.
    daemon.emit('session.control', <String, dynamic>{
      'action': 'clipboard',
      'text': 'while view only',
    });
    await tester.pump();
    expect(clipboard.writes, isNot(contains('while view only')));

    daemon.emit('session.permission', <String, dynamic>{
      'session_id': 's',
      'view': true,
      'control': true,
    });
    await tester.pump(const Duration(milliseconds: 10));
    expect(
      daemon.callsTo('session.control')
          .where((p) => p['action'] == 'clipboard_sync' && p['enabled'] == true)
          .length,
      2,
      reason: 'control restored re-announces clipboard sync',
    );
    await controller.setClipboardSync(false);
    expect(
      daemon.callsTo('session.control').last['action'],
      'clipboard_sync',
    );
    expect(daemon.callsTo('session.control').last['enabled'], isFalse);
    expect(controller.clipboardSyncEnabled, isFalse);
    clipboard.text = 'after disable';
    final countAfterDisable = daemon.callsTo('session.control')
        .where((p) => p['action'] == 'clipboard')
        .length;
    await tester.pump(const Duration(milliseconds: 1200));
    expect(
      daemon.callsTo('session.control')
          .where((p) => p['action'] == 'clipboard')
          .length,
      countAfterDisable,
    );
    disposed = true;
    controller.dispose();
    await tester.pump(const Duration(seconds: 1));
  });
}