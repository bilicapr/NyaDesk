import 'dart:async';

import 'wire.dart';

/// Transport-agnostic view of the daemon control channel.
///
/// Windows uses a named pipe ([DaemonPipe]) and Linux/macOS use an XDG runtime
/// socket ([UnixDaemonPipe]), but everything above this interface — the hello
/// handshake, request ids, video frames — is identical.
abstract interface class DaemonPipeApi {
  /// Frames arriving from the daemon.
  Stream<IpcFrame> get frames;

  /// Fatal transport errors; the pipe is closed by the time one arrives.
  Stream<Object> get errors;

  /// Writes one frame, throwing when the channel is gone.
  Future<void> send(int kind, List<int> payload);

  /// Releases the channel; safe to call twice.
  void close();
}
