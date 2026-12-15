import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'pipe.dart' show PipeException;
import 'pipe_api.dart';
import 'wire.dart';

/// Darwin's `sun_path` has room for 103 bytes plus the terminating NUL. The Go
/// daemon enforces the same limit in `apps/network/internal/ipc/endpoint_unix.go`.
const int maxSocketPathBytes = 103;

/// Resolves the control socket for [profile] exactly like the daemon does:
/// `$XDG_RUNTIME_DIR/nyadesk/<profile>/net.sock` when that path is usable, and
/// `/tmp/nyadesk-<uid>/<profile>/net.sock` otherwise.
String unixDaemonSocketPath(String profile) {
  final runtime = Platform.environment['XDG_RUNTIME_DIR'];
  if (runtime != null && _usableRuntimeDir(runtime)) {
    if (_fitsRuntime(runtime, profile)) {
      return '$runtime/nyadesk/$profile/net.sock';
    }
  }
  return '/tmp/nyadesk-${_effectiveUid()}/$profile/net.sock';
}

/// Resolves the media socket for [profile] with the same rules as the daemon:
/// the XDG path is only used when the longer media socket name still fits.
String unixDaemonMediaSocketPath(String profile) {
  final runtime = Platform.environment['XDG_RUNTIME_DIR'];
  if (runtime != null && _usableRuntimeDir(runtime)) {
    if (_fitsRuntime(runtime, profile)) {
      return '$runtime/nyadesk/$profile/net-media.sock';
    }
  }
  return '/tmp/nyadesk-${_effectiveUid()}/$profile/net-media.sock';
}

/// Both sockets share the XDG directory, so the media name decides whether it
/// fits in `sun_path`; the Go daemon uses exactly the same test.
bool _fitsRuntime(String runtime, String profile) =>
    '$runtime/nyadesk/$profile/net-media.sock'.length <= maxSocketPathBytes;

bool _usableRuntimeDir(String runtime) {
  if (!runtime.startsWith('/') || runtime.contains('/../') || runtime == '/') {
    return false;
  }
  for (final code in runtime.codeUnits) {
    if (code < 0x20 || code > 0x7e) return false;
  }
  return true;
}

int _effectiveUid() {
  try {
    final status = File('/proc/self/status');
    if (status.existsSync()) {
      for (final line in status.readAsLinesSync()) {
        if (line.startsWith('Uid:')) {
          final fields = line.split(RegExp(r'\s+'));
          if (fields.length > 1) return int.parse(fields[1]);
        }
      }
    }
  } on Object {
    // Not Linux, or the status file is unreadable: fall through to `id -u`.
  }
  try {
    final result = Process.runSync('id', const <String>['-u']);
    if (result.exitCode == 0) return int.parse('${result.stdout}'.trim());
  } on Object {
    // Leave the uid at zero; the socket path will simply not be found.
  }
  return 0;
}

/// Unix-domain socket transport for the daemon control channel.
final class UnixDaemonPipe implements DaemonPipeApi {
  UnixDaemonPipe._(this._socket, this.path) {
    _subscription = _socket.listen(
      _onData,
      onError: _fail,
      onDone: _onDone,
      cancelOnError: false,
    );
  }

  /// Retries until the daemon has created the socket, mirroring the named-pipe
  /// attach loop in [DaemonPipe.connect].
  static Future<UnixDaemonPipe> connect(
    String profile, {
    Duration timeout = const Duration(seconds: 15),
    String? pathOverride,
    bool media = false,
  }) async {
    final path =
        pathOverride ??
        (media
            ? unixDaemonMediaSocketPath(profile)
            : unixDaemonSocketPath(profile));
    final deadline = DateTime.now().add(timeout);
    Object? lastError;
    while (DateTime.now().isBefore(deadline)) {
      try {
        final socket = await Socket.connect(
          InternetAddress(path, type: InternetAddressType.unix),
          0,
          timeout: const Duration(seconds: 2),
        );
        return UnixDaemonPipe._(socket, path);
      } on Object catch (error) {
        lastError = error;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
    throw PipeException(
      'could not open $path${lastError == null ? '' : ' ($lastError)'}',
    );
  }

  final Socket _socket;
  final String path;

  late final StreamSubscription<Uint8List> _subscription;
  final StreamController<IpcFrame> _frames =
      StreamController<IpcFrame>.broadcast();
  final StreamController<Object> _errors = StreamController<Object>.broadcast();
  final List<int> _pending = <int>[];
  bool _closed = false;

  @override
  Stream<IpcFrame> get frames => _frames.stream;

  @override
  Stream<Object> get errors => _errors.stream;

  /// Unix sockets carry no kernel-attested peer image; the private runtime
  /// directory is the trust boundary here.
  @override
  PipeServerIdentity? get serverIdentity => null;

  @override
  Future<void> send(int kind, List<int> payload) async {
    if (_closed) throw const PipeException('pipe is closed');
    final frame = encodeFrame(kind, payload);
    try {
      _socket.add(frame);
      await _socket.flush();
    } on Object catch (error) {
      throw PipeException('write failed: $error');
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_subscription.cancel());
    _socket.destroy();
    if (!_frames.isClosed) unawaited(_frames.close());
    if (!_errors.isClosed) unawaited(_errors.close());
  }

  void _onData(Uint8List chunk) {
    _pending.addAll(chunk);
    while (true) {
      if (_pending.length < IpcLimits.headerSize) return;
      // Wire format: u32 little-endian length (kind byte included), u8 kind,
      // then the payload — the same layout the Go FrameReader uses.
      final length =
          _pending[0] |
          (_pending[1] << 8) |
          (_pending[2] << 16) |
          (_pending[3] << 24);
      if (length < 1 || length > IpcLimits.maxFrame) {
        _fail(PipeException('daemon announced a $length byte frame on $path'));
        return;
      }
      final total = 4 + length;
      if (_pending.length < total) return;
      final kind = _pending[4];
      final payload = Uint8List.fromList(_pending.sublist(5, total));
      _pending.removeRange(0, total);
      if (!_frames.isClosed) _frames.add(IpcFrame(kind, payload));
      if (_closed) return;
    }
  }

  void _fail(Object error) {
    if (_closed) return;
    if (!_errors.isClosed) _errors.add(error);
    close();
  }

  void _onDone() {
    if (_closed) return;
    if (!_errors.isClosed) {
      _errors.add(const PipeException('daemon closed the control pipe'));
    }
    close();
  }
}
