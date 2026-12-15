import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/app/app_state.dart';
import 'package:nyadesk_ui/desktop/ipc/net_client.dart';

class _Daemon {
  final events = StreamController<DaemonEvent>.broadcast(sync: true);
  final closed = StreamController<Object>.broadcast(sync: true);
  bool signal = false;
  int reads = 0;
  int inputs = 0;
  Completer<Map<String, dynamic>>? pendingInfo;
  Completer<Map<String, dynamic>>? pendingClose;

  Future<DaemonLink> connect() async => DaemonLink(
    helloResult: const {'server_connected': true},
    events: events.stream,
    closed: closed.stream,
    videoFrames: const Stream.empty(),
    sendInput: (_) async {
      inputs++;
    },
    close: () async {},
    call: (method, params) async {
      if (method == 'device.info') {
        reads++;
        if (pendingInfo != null) return pendingInfo!.future;
        return {'server_connected': signal, 'allow_connections': false};
      }
      if (method == 'session.close' && pendingClose != null) {
        return pendingClose!.future;
      }
      return <String, dynamic>{};
    },
  );

  void state(String id, String state) => events.add(
    DaemonEvent('session.state', {'session_id': id, 'state': state}),
  );
  void stats(String id) => events.add(
    DaemonEvent('session.stats', {'session_id': id, 'rtt_ms': 42}),
  );
}

void main() {
  testWidgets('polls signaling independently of IPC and keeps daemon values', (
    tester,
  ) async {
    final daemon = _Daemon();
    final controller = AppController.forTesting(daemon.connect);
    await controller.start();
    expect(controller.online, isTrue);
    expect(controller.serverConnected, isFalse);
    // F-11: allow_connections is owned by the daemon's device.info now; the
    // UI no longer overlays a local value on top of it.
    expect(controller.deviceInfo['allow_connections'], isFalse);
    daemon.signal = true;
    await tester.pump(const Duration(seconds: 5));
    expect(controller.serverConnected, isTrue);
    expect(controller.deviceInfo['allow_connections'], isFalse);
    daemon.signal = false;
    await controller.refresh();
    expect(controller.serverConnected, isFalse);
    expect(controller.deviceInfo['allow_connections'], isFalse);
    controller.dispose();
    await tester.pump(const Duration(seconds: 10));
    expect(daemon.reads, 3);
  });

  testWidgets(
    'disconnect clears live state; old RPC cannot update replacement IPC',
    (tester) async {
      final old = _Daemon()..signal = true;
      final replacement = _Daemon();
      var daemon = old;
      final controller = AppController.forTesting(() => daemon.connect());
      await controller.start();
      old.state('a', 'connected');
      old.stats('a');
      old.events.add(
        const DaemonEvent('session.incoming', {'session_id': 'request'}),
      );
      expect(controller.sessionConnected, isTrue);
      expect(controller.lastStats, isNotEmpty);
      old.pendingInfo = Completer();
      final pending = controller.refresh();
      old.closed.add('offline');
      expect(controller.online, isFalse);
      expect(controller.hasSession, isFalse);
      expect(controller.sessionConnected, isFalse);
      expect(controller.sessionId, isNull);
      expect(controller.incoming, isNull);
      expect(controller.serverConnected, isFalse);
      expect(controller.lastStats, isEmpty);
      expect(controller.videoFrames, isNull);
      await controller.sendInput({'kind': 'key'});
      expect(old.inputs, 0);
      daemon = replacement;
      await tester.pump(const Duration(seconds: 3));
      expect(controller.online, isTrue);
      old.pendingInfo!.complete({'server_connected': true});
      await pending;
      old.state('a', 'connected');
      expect(controller.hasSession, isFalse);
      expect(controller.serverConnected, isFalse);
      controller.dispose();
    },
  );

  test(
    'switch isolates stats and late hang-up; terminal state clears stats',
    () async {
      final daemon = _Daemon();
      final controller = AppController.forTesting(daemon.connect);
      addTearDown(controller.dispose);
      await controller.start();
      daemon.state('a', 'connected');
      daemon.stats('a');
      expect(controller.lastStats['rtt_ms'], 42);
      daemon.pendingClose = Completer();
      final closing = controller.hangUp();
      daemon.state('b', 'connected');
      daemon.stats('a');
      daemon.state('a', 'closed');
      daemon.pendingClose!.complete({});
      await closing;
      expect(controller.sessionId, 'b');
      expect(controller.lastStats, isEmpty);
      daemon.stats('b');
      expect(controller.lastStats['session_id'], 'b');
      daemon.state('b', 'failed');
      daemon.stats('b');
      expect(controller.lastStats, isEmpty);
      expect(controller.hasSession, isFalse);
      daemon.state('c', 'connected');
      daemon.stats('c');
      await controller.hangUp();
      expect(controller.sessionId, isNull);
      expect(controller.lastStats, isEmpty);
    },
  );
}
