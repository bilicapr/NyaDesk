import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'pipe_api.dart';
import 'pipe_factory.dart';
import 'wire.dart';

/// Thrown when the daemon answers a call with an error envelope.
final class DaemonFault implements Exception {
  const DaemonFault(this.code, this.message, this.method);

  final String code;
  final String message;
  final String method;

  @override
  String toString() => '$method failed: $code ($message)';
}

/// Typed client for the Go daemon's control pipe.
///
/// Mirrors `apps/desktop/ui/src/netclient.cpp`: one `hello` handshake, then
/// `{id, method, params}` requests answered by `{id, ok, result}` and
/// unsolicited `{event, data}` messages. Video arrives on the same pipe as
/// kind-2 frames and is decoded by the Rust core through FFI.
final class NetClient {
  NetClient._(this._pipe, this.profile) {
    _subscription = _pipe.frames.listen(_onFrame, onError: _fail);
    _errorSubscription = _pipe.errors.listen(_fail);
  }

  final String profile;
  final DaemonPipeApi _pipe;
  late final StreamSubscription<IpcFrame> _subscription;
  late final StreamSubscription<Object> _errorSubscription;

  final Map<String, Completer<Map<String, dynamic>>> _pending = {};
  final Map<String, String> _pendingMethods = {};
  final StreamController<DaemonEvent> _events = StreamController.broadcast();
  final StreamController<Uint8List> _video = StreamController.broadcast();
  final StreamController<Object> _closed = StreamController.broadcast();
  int _nextId = 0;
  bool _shut = false;
  Map<String, dynamic> _hello = const {};

  /// The daemon's answer to `hello` (device id, name, version, limits).
  Map<String, dynamic> get helloResult => _hello;

  Stream<DaemonEvent> get events => _events.stream;
  Stream<Uint8List> get videoFrames => _video.stream;
  Stream<Object> get closed => _closed.stream;
  bool get isOpen => !_shut;

  static Future<NetClient> connect({
    String profile = 'default',
    String? profileOverride,
  }) async {
    final effective = profileOverride ?? profile;
    final pipe = await connectDaemonPipe(effective);
    final client = NetClient._(pipe, effective);
    await client._handshake();
    return client;
  }

  Future<void> _handshake() async {
    _hello = await call('hello', {
      'role': 'ui',
      'profile': profile,
      'proto': IpcLimits.proto,
      'name': 'nyadesk-flutter',
    });
    final device = _hello['device'] ?? _hello['device_id'];
    if (device is! String || device.isEmpty) {
      throw const DaemonFault(
          'HANDSHAKE_FAILED', 'hello returned no device id', 'hello');
    }
  }

  void _onFrame(IpcFrame frame) {
    switch (frame.kind) {
      case IpcKind.video:
        if (!_video.isClosed) _video.add(frame.payload);
      case IpcKind.control:
        final message = frame.asJson;
        if (message == null) return;
        final id = message['id'];
        if (id is String) {
          final completer = _pending.remove(id);
          if (completer != null) {
            if (message['ok'] == true) {
              final result = message['result'];
              completer.complete(
                  result is Map<String, dynamic> ? result : <String, dynamic>{});
            } else {
              final error = message['error'];
              final code = error is Map ? '${error['code'] ?? 'ERROR'}' : 'ERROR';
              final text = error is Map
                  ? '${error['message'] ?? 'request failed'}'
                  : 'request failed';
              completer.completeError(DaemonFault(
                  code, text, _pendingMethods.remove(id) ?? 'request'));
            }
          }
          return;
        }
        final event = message['event'];
        if (event is String && !_events.isClosed) {
          _events.add(DaemonEvent(event, message['data']));
        }
      case IpcKind.input:
        // Input events are host-to-UI state (cursor position, key release);
        // they travel as JSON on the control peer.
        final message = frame.asJson;
        if (message != null && !_events.isClosed) {
          final event = message['event'];
          if (event is String) _events.add(DaemonEvent(event, message['data']));
        }
    }
  }

  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> params = const {},
  ]) async {
    if (_shut) {
      throw DaemonFault('CLOSED', 'daemon pipe is closed', method);
    }
    final id = 'f${DateTime.now().microsecondsSinceEpoch}-${_nextId++}';
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _pendingMethods[id] = method;
    final payload = utf8.encode(jsonEncode({
      'id': id,
      'method': method,
      'params': params,
    }));
    try {
      await _pipe.send(IpcKind.control, payload);
    } on Object {
      _pending.remove(id);
      _pendingMethods.remove(id);
      rethrow;
    }
    return completer.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () {
        _pending.remove(id);
        _pendingMethods.remove(id);
        throw DaemonFault('TIMEOUT', 'no answer within 20s', method);
      },
    );
  }

  /// Sends a coalesced input event on the control pipe (kind 3).
  Future<void> sendInput(Map<String, dynamic> event) {
    return _pipe.send(IpcKind.input, utf8.encode(jsonEncode(event)));
  }

  void _fail(Object error) {
    if (_shut) return;
    _shut = true;
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(error);
      }
    }
    _pending.clear();
    if (!_closed.isClosed) _closed.add(error);
  }

  Future<void> close() async {
    if (_shut) return;
    _shut = true;
    _pipe.close();
    await _subscription.cancel();
    await _errorSubscription.cancel();
    await _events.close();
    await _video.close();
    await _closed.close();
  }
}

final class DaemonEvent {
  const DaemonEvent(this.name, this.data);

  final String name;
  final Object? data;

  Map<String, dynamic> get asMap =>
      data is Map<String, dynamic> ? data as Map<String, dynamic> : const {};
}
