import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'pipe_api.dart';
import 'pipe_factory.dart';
import 'pipe_peer.dart';
import 'wire.dart';

/// Opens one daemon pipe for [profile] (control or media). Injectable so tests
/// can drive the client without a real daemon.
typedef DaemonPipeOpener = Future<DaemonPipeApi> Function(String profile);

/// Checks a freshly opened pipe's server before the handshake runs on it.
typedef DaemonPipeVerifier =
    Future<void> Function(DaemonPipeApi pipe, String? expectedImage);

/// Thrown when the daemon answers a call with an error envelope.
final class DaemonFault implements Exception {
  const DaemonFault(this.code, this.message, this.method);

  final String code;
  final String message;
  final String method;

  @override
  String toString() => '$method failed: $code ($message)';
}

/// Typed client for the Go daemon's two IPC pipes.
///
/// The control pipe carries `hello`, request/response envelopes and host
/// events. The media pipe is a second connection that first sends
/// `media.hello` and then receives the Video/Audio/File frames the daemon
/// broadcasts — the control peer never gets them (router.go), so a client
/// with only one pipe stays silent on video and audio.
final class NetClient {
  NetClient._(this._pipe, this._media, this.profile, this.requestTimeout) {
    _subscription = _pipe.frames.listen(_onFrame, onError: _fail);
    _errorSubscription = _pipe.errors.listen(_fail);
    _mediaSubscription = _media.frames.listen(_onMediaFrame, onError: _fail);
    _mediaErrorSubscription = _media.errors.listen(_fail);
  }

  final String profile;

  /// How long a request waits for its reply before failing with TIMEOUT.
  /// Injectable so tests do not have to wait the production 20 seconds.
  final Duration requestTimeout;
  final DaemonPipeApi _pipe;
  final DaemonPipeApi _media;
  late final StreamSubscription<IpcFrame> _subscription;
  late final StreamSubscription<Object> _errorSubscription;
  late final StreamSubscription<IpcFrame> _mediaSubscription;
  late final StreamSubscription<Object> _mediaErrorSubscription;

  final Map<String, Completer<Map<String, dynamic>>> _pending = {};
  final Map<String, String> _pendingMethods = {};
  final StreamController<DaemonEvent> _events = StreamController.broadcast();
  final StreamController<Uint8List> _video = StreamController.broadcast();
  final StreamController<Uint8List> _audio = StreamController.broadcast();
  final StreamController<Object> _closed = StreamController.broadcast();
  int _nextId = 0;
  bool _shut = false;
  Map<String, dynamic> _hello = const {};
  Future<void>? _releasing;

  /// The daemon's answer to `hello` (device id, name, version, limits).
  Map<String, dynamic> get helloResult => _hello;

  Stream<DaemonEvent> get events => _events.stream;

  /// Encoded video packets (kind 2) from the media pipe.
  Stream<Uint8List> get videoFrames => _video.stream;

  /// Encoded audio frames (kind 5) from the media pipe. The desktop shell
  /// does not play audio yet; the stream is exposed for consumers that do.
  Stream<Uint8List> get audioFrames => _audio.stream;

  Stream<Object> get closed => _closed.stream;
  bool get isOpen => !_shut;

  /// Opens both daemon pipes, proves each server is the expected daemon
  /// image, and completes both handshakes before returning a usable client.
  ///
  /// Any failure along the way — verification, opening the media pipe, either
  /// handshake — releases whatever was already opened and closes the streams,
  /// so a failed connect never leaks a pipe, an isolate or a subscription.
  static Future<NetClient> connect({
    String profile = 'default',
    String? profileOverride,
    String? expectedDaemonImage,
    DaemonPipeOpener? openControlPipe,
    DaemonPipeOpener? openMediaPipe,
    DaemonPipeVerifier? verifyServer,
    Duration requestTimeout = const Duration(seconds: 20),
  }) async {
    final effective = profileOverride ?? profile;
    final openControl = openControlPipe ?? connectDaemonPipe;
    final openMedia = openMediaPipe ?? connectDaemonMediaPipe;
    final verify = verifyServer ?? _verifyServer;
    DaemonPipeApi? control;
    DaemonPipeApi? media;
    NetClient? client;
    try {
      control = await openControl(effective);
      await verify(control, expectedDaemonImage);
      media = await openMedia(effective);
      await verify(media, expectedDaemonImage);
      final connected = NetClient._(control, media, effective, requestTimeout);
      client = connected;
      await connected._handshake();
      return connected;
    } on Object {
      if (client != null) {
        await client.close();
      } else {
        control?.close();
        media?.close();
      }
      rethrow;
    }
  }

  static Future<void> _verifyServer(DaemonPipeApi pipe, String? expected) =>
      verifyDaemonPipeServer(pipe, expectedExecutable: expected);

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
        'HANDSHAKE_FAILED',
        'hello returned no device id',
        'hello',
      );
    }
    // Matches cmd/net-cli/ipc.go: the media peer registers with only its role.
    await _call(_media, 'media.hello', {'role': 'ui'});
  }

  void _onFrame(IpcFrame frame) {
    switch (frame.kind) {
      case IpcKind.video:
        _addVideo(frame.payload);
      case IpcKind.audio:
        _addAudio(frame.payload);
      case IpcKind.control:
        _onControl(frame);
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

  /// The media peer only ever sends broadcast frames; control envelopes
  /// (the media.hello reply, or an error) still share the request table.
  void _onMediaFrame(IpcFrame frame) {
    switch (frame.kind) {
      case IpcKind.video:
        _addVideo(frame.payload);
      case IpcKind.audio:
        _addAudio(frame.payload);
      case IpcKind.control:
        _onControl(frame);
    }
  }

  void _addVideo(Uint8List payload) {
    if (!_video.isClosed) _video.add(payload);
  }

  void _addAudio(Uint8List payload) {
    if (!_audio.isClosed) _audio.add(payload);
  }

  void _onControl(IpcFrame frame) {
    final message = frame.asJson;
    if (message == null) return;
    final id = message['id'];
    if (id is String) {
      final completer = _pending.remove(id);
      // The method entry is consumed on every outcome, including success.
      final method = _pendingMethods.remove(id) ?? 'request';
      if (completer == null || completer.isCompleted) return;
      if (message['ok'] == true) {
        final result = message['result'];
        completer.complete(
          result is Map<String, dynamic> ? result : <String, dynamic>{},
        );
      } else {
        final error = message['error'];
        final code = error is Map ? '${error['code'] ?? 'ERROR'}' : 'ERROR';
        final text = error is Map
            ? '${error['message'] ?? 'request failed'}'
            : 'request failed';
        completer.completeError(DaemonFault(code, text, method));
      }
      return;
    }
    final event = message['event'];
    if (event is String && !_events.isClosed) {
      _events.add(DaemonEvent(event, message['data']));
    }
  }

  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> params = const {},
  ]) => _call(_pipe, method, params);

  Future<Map<String, dynamic>> _call(
    DaemonPipeApi pipe,
    String method,
    Map<String, dynamic> params,
  ) async {
    if (_shut) {
      throw DaemonFault('CLOSED', 'daemon pipe is closed', method);
    }
    final id = 'f${DateTime.now().microsecondsSinceEpoch}-${_nextId++}';
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _pendingMethods[id] = method;
    final payload = utf8.encode(
      jsonEncode({'id': id, 'method': method, 'params': params}),
    );
    try {
      await pipe.send(IpcKind.control, payload);
    } on Object {
      _pending.remove(id);
      _pendingMethods.remove(id);
      rethrow;
    }
    return completer.future.timeout(
      requestTimeout,
      onTimeout: () {
        _pending.remove(id);
        _pendingMethods.remove(id);
        throw DaemonFault(
          'TIMEOUT',
          'no answer within ${requestTimeout.inMilliseconds}ms',
          method,
        );
      },
    );
  }

  /// Method names retained for outstanding requests. Every terminal outcome
  /// (reply, error, timeout, send failure, transport failure, close) must
  /// release the entry; tests assert this returns to zero.
  int get pendingMethodCount => _pendingMethods.length;

  /// Outstanding request completers; same cleanup contract as above.
  int get pendingRequestCount => _pending.length;

  /// True once all four outgoing streams have been closed.
  bool get streamsClosed =>
      _events.isClosed &&
      _video.isClosed &&
      _audio.isClosed &&
      _closed.isClosed;

  /// Sends a coalesced input event on the control pipe (kind 3).
  Future<void> sendInput(Map<String, dynamic> event) {
    return _pipe.send(IpcKind.input, utf8.encode(jsonEncode(event)));
  }

  /// Fatal transport error: fails every pending call, tells listeners and
  /// tears both pipes down. The [_closed] event is delivered before close
  /// completes.
  void _fail(Object error) {
    if (_shut) return;
    _shut = true;
    _failPending(error);
    if (!_closed.isClosed) _closed.add(error);
    unawaited(_release());
  }

  void _failPending(Object error) {
    final pending = Map<String, Completer<Map<String, dynamic>>>.of(_pending);
    _pending.clear();
    _pendingMethods.clear();
    for (final completer in pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
  }

  /// Releases pipes, subscriptions and controllers exactly once. Idempotent:
  /// handshake failure, [_fail] and an explicit [close] may all reach it.
  Future<void> _release() {
    final running = _releasing;
    if (running != null) return running;
    final future = _releaseOnce();
    _releasing = future;
    return future;
  }

  Future<void> _releaseOnce() async {
    _pipe.close();
    _media.close();
    await _subscription.cancel();
    await _errorSubscription.cancel();
    await _mediaSubscription.cancel();
    await _mediaErrorSubscription.cancel();
    if (!_events.isClosed) await _events.close();
    if (!_video.isClosed) await _video.close();
    if (!_audio.isClosed) await _audio.close();
    if (!_closed.isClosed) await _closed.close();
  }

  /// Graceful close. Safe after [_fail] or a failed handshake: it still drives
  /// the shared release and completes when every pipe and stream is closed.
  Future<void> close() {
    if (!_shut) {
      _shut = true;
      _failPending(
        const DaemonFault('CLOSED', 'daemon pipe is closed', 'request'),
      );
    }
    return _release();
  }
}

final class DaemonEvent {
  const DaemonEvent(this.name, this.data);

  final String name;
  final Object? data;

  Map<String, dynamic> get asMap =>
      data is Map<String, dynamic> ? data as Map<String, dynamic> : const {};
}
