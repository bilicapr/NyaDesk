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

  /// The process owning the server end of the channel, as reported by the
  /// operating system. Transports that cannot attest it (Unix sockets, which
  /// are protected by their private directory) return null.
  PipeServerIdentity? get serverIdentity;
}

/// Kernel-attested identity of the daemon process on the other end of a pipe.
final class PipeServerIdentity {
  const PipeServerIdentity(this.pid, this.imagePath);

  final int pid;

  /// Full path of the executable image, as returned by the OS.
  final String imagePath;

  @override
  String toString() => 'PipeServerIdentity(pid: $pid, image: $imagePath)';
}
