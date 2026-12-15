import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/ipc/net_client.dart';
import 'package:nyadesk_ui/desktop/ipc/pipe_api.dart';
import 'package:nyadesk_ui/desktop/ipc/wire.dart';

/// Fake daemon channel: records what the client sent and lets a test inject
/// replies (or stay silent) on the control and media pipes independently.
class _FakePipe implements DaemonPipeApi {
  _FakePipe({this.serverIdentity});

  @override
  final PipeServerIdentity? serverIdentity;

  /// Builds the reply envelope for a sent request; null means no reply.
  Map<String, dynamic>? Function(
    Object? id,
    String method,
    Map<String, dynamic> params,
  )?
  reply;

  final StreamController<IpcFrame> _frames =
      StreamController<IpcFrame>.broadcast();
  final StreamController<Object> _errors = StreamController<Object>.broadcast();
  final List<(int, List<int>)> sent = [];
  bool closed = false;
  bool failSend = false;
  int closeCalls = 0;

  @override
  Stream<IpcFrame> get frames => _frames.stream;

  @override
  Stream<Object> get errors => _errors.stream;

  bool get hasListeners => _frames.hasListener || _errors.hasListener;

  @override
  Future<void> send(int kind, List<int> payload) async {
    if (closed) throw StateError('pipe closed');
    if (failSend) throw StateError('send refused');
    sent.add((kind, List<int>.of(payload)));
    if (kind != IpcKind.control) return;
    final message = jsonDecode(utf8.decode(payload)) as Map<String, dynamic>;
    final response = reply?.call(
      message['id'],
      '${message['method']}',
      (message['params'] as Map?)?.cast<String, dynamic>() ?? const {},
    );
    if (response != null) {
      scheduleMicrotask(() {
        if (!_frames.isClosed) {
          _frames.add(
            IpcFrame(
              IpcKind.control,
              Uint8List.fromList(utf8.encode(jsonEncode(response))),
            ),
          );
        }
      });
    }
  }

  List<Map<String, dynamic>> sentJson() => sent
      .map((entry) => jsonDecode(utf8.decode(entry.$2)) as Map<String, dynamic>)
      .toList();

  void emitFrame(int kind, List<int> payload) {
    if (!_frames.isClosed) {
      _frames.add(IpcFrame(kind, Uint8List.fromList(payload)));
    }
  }

  void emitJson(Map<String, dynamic> json) =>
      emitFrame(IpcKind.control, utf8.encode(jsonEncode(json)));

  void emitError(Object error) {
    if (!_errors.isClosed) _errors.add(error);
  }

  @override
  void close() {
    closeCalls++;
    closed = true;
    if (!_frames.isClosed) unawaited(_frames.close());
    if (!_errors.isClosed) unawaited(_errors.close());
  }
}

Map<String, dynamic> _ok(Object? id, Map<String, dynamic> result) => {
  'id': id,
  'ok': true,
  'result': result,
};

Map<String, dynamic> _error(Object? id, String code, String message) => {
  'id': id,
  'ok': false,
  'error': {'code': code, 'message': message},
};

Map<String, dynamic>? _daemonReplies(
  Object? id,
  String method,
  Map<String, dynamic> params,
) {
  switch (method) {
    case 'hello':
      return _ok(id, {'device': 'dev-1', 'name': 'Test Device'});
    case 'media.hello':
      return _ok(id, {'role': 'media'});
    default:
      return _ok(id, {});
  }
}

Future<NetClient> _connect(
  _FakePipe control,
  _FakePipe media, {
  Duration requestTimeout = const Duration(seconds: 5),
}) {
  control.reply ??= _daemonReplies;
  media.reply ??= _daemonReplies;
  return NetClient.connect(
    profile: 'work',
    openControlPipe: (_) async => control,
    openMediaPipe: (_) async => media,
    verifyServer: (_, _) async {},
    requestTimeout: requestTimeout,
  );
}

void main() {
  test(
    'connect opens control then media, registers the UI peer and routes media frames',
    () async {
      const daemon = r'C:\NyaDesk\nyadesk-net.exe';
      final control = _FakePipe(
        serverIdentity: const PipeServerIdentity(4242, daemon),
      );
      final media = _FakePipe(
        serverIdentity: const PipeServerIdentity(4242, daemon),
      );
      control.reply = _daemonReplies;
      media.reply = _daemonReplies;
      final opened = <String>[];
      final client = await NetClient.connect(
        profile: 'work',
        expectedDaemonImage: daemon,
        openControlPipe: (profile) async {
          opened.add('control:$profile');
          return control;
        },
        openMediaPipe: (profile) async {
          opened.add('media:$profile');
          return media;
        },
      );
      expect(opened, ['control:work', 'media:work']);
      expect(client.helloResult['device'], 'dev-1');

      final controlSent = control.sentJson();
      expect(controlSent, hasLength(1));
      expect(controlSent.single['method'], 'hello');
      expect(controlSent.single['params'], {
        'role': 'ui',
        'profile': 'work',
        'proto': IpcLimits.proto,
        'name': 'nyadesk-flutter',
      });

      // The media pipe is a second connection with its own media.hello; the
      // daemon only broadcasts Video/Audio to peers registered there.
      final mediaSent = media.sentJson();
      expect(mediaSent, hasLength(1));
      expect(mediaSent.single['method'], 'media.hello');
      expect(mediaSent.single['params'], {'role': 'ui'});

      final video = client.videoFrames.first;
      media.emitFrame(IpcKind.video, const [0, 0, 0, 1, 9]);
      expect(await video, [0, 0, 0, 1, 9]);

      final audio = client.audioFrames.first;
      media.emitFrame(IpcKind.audio, const [1, 2, 3]);
      expect(await audio, [1, 2, 3]);

      final event = client.events.first;
      control.emitJson({
        'event': 'session.state',
        'data': {'state': 'connected'},
      });
      final received = await event;
      expect(received.name, 'session.state');
      expect(received.asMap, {'state': 'connected'});

      await client.close();
      expect(client.isOpen, isFalse);
      expect(client.streamsClosed, isTrue);
      expect(control.closed, isTrue);
      expect(media.closed, isTrue);
      expect(control.closeCalls, 1);
      expect(media.closeCalls, 1);
      expect(control.hasListeners, isFalse);
      expect(media.hasListeners, isFalse);
    },
  );

  test(
    'pending method and completer entries are released on success, error, timeout and send failure',
    () async {
      final control = _FakePipe();
      final media = _FakePipe();
      control.reply = (id, method, params) {
        switch (method) {
          case 'hello':
            return _ok(id, {'device': 'dev-1'});
          case 'media.hello':
            return _ok(id, {'role': 'media'});
          case 'ping':
            return _ok(id, {'pong': true});
          case 'explode':
            return _error(id, 'BOOM', 'kaput');
          case 'slow':
            return null;
          default:
            return _ok(id, {});
        }
      };
      final client = await _connect(
        control,
        media,
        requestTimeout: const Duration(milliseconds: 80),
      );

      expect(await client.call('ping'), {'pong': true});
      expect(client.pendingMethodCount, 0, reason: 'success');
      expect(client.pendingRequestCount, 0, reason: 'success');

      await expectLater(
        client.call('explode'),
        throwsA(
          isA<DaemonFault>()
              .having((fault) => fault.code, 'code', 'BOOM')
              .having((fault) => fault.method, 'method', 'explode')
              .having((fault) => fault.message, 'message', contains('kaput')),
        ),
      );
      expect(client.pendingMethodCount, 0, reason: 'error reply');
      expect(client.pendingRequestCount, 0, reason: 'error reply');

      await expectLater(
        client.call('slow'),
        throwsA(
          isA<DaemonFault>()
              .having((fault) => fault.code, 'code', 'TIMEOUT')
              .having((fault) => fault.method, 'method', 'slow'),
        ),
      );
      expect(client.pendingMethodCount, 0, reason: 'timeout');
      expect(client.pendingRequestCount, 0, reason: 'timeout');

      control.failSend = true;
      await expectLater(client.call('ping'), throwsA(isA<StateError>()));
      control.failSend = false;
      expect(client.pendingMethodCount, 0, reason: 'send failure');
      expect(client.pendingRequestCount, 0, reason: 'send failure');

      await client.close();
    },
  );

  test(
    'a failed handshake closes both pipes and cancels every subscription',
    () async {
      for (final failing in ['hello', 'media.hello']) {
        final control = _FakePipe();
        final media = _FakePipe();
        Map<String, dynamic>? replies(
          Object? id,
          String method,
          Map<String, dynamic> params,
        ) {
          if (method == failing) return _error(id, 'DENIED', 'refused');
          return _daemonReplies(id, method, params);
        }

        control.reply = replies;
        media.reply = replies;
        final error = await NetClient.connect(
          profile: 'work',
          openControlPipe: (_) async => control,
          openMediaPipe: (_) async => media,
          verifyServer: (_, _) async {},
        ).then<Object?>((client) => null, onError: (Object error) => error);
        expect(error, isA<DaemonFault>(), reason: failing);
        expect(control.closed, isTrue, reason: failing);
        expect(media.closed, isTrue, reason: failing);
        expect(control.closeCalls, 1, reason: failing);
        expect(media.closeCalls, 1, reason: failing);
        await pumpEventQueue();
        expect(
          control.hasListeners,
          isFalse,
          reason: 'control subscriptions after $failing failure',
        );
        expect(
          media.hasListeners,
          isFalse,
          reason: 'media subscriptions after $failing failure',
        );
      }
    },
  );

  test(
    'a transport failure closes all four streams and a later close still completes once',
    () async {
      final control = _FakePipe();
      final media = _FakePipe();
      final client = await _connect(control, media);
      final drained = Future.wait([
        client.events.drain<void>(),
        client.videoFrames.drain<void>(),
        client.audioFrames.drain<void>(),
      ]);
      final closedEvent = client.closed.first;
      control.emitError(StateError('pipe died'));
      expect(await closedEvent, isA<StateError>());

      // close() must not early-return after _fail: it drives the shared release.
      await client.close();
      await drained.timeout(const Duration(seconds: 2));
      expect(client.streamsClosed, isTrue);
      expect(control.closed, isTrue);
      expect(media.closed, isTrue);
      expect(control.closeCalls, 1);
      expect(media.closeCalls, 1);
      await client.close();
      expect(control.closeCalls, 1);
      expect(media.closeCalls, 1);
      await expectLater(client.call('ping'), throwsA(isA<DaemonFault>()));
    },
  );
}
