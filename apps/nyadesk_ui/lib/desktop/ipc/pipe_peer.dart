import 'dart:io';

import 'pipe.dart' show PipeException;
import 'pipe_api.dart';

/// Executable name of the Go network daemon on Windows.
const String daemonImageName = 'nyadesk-net.exe';

/// Verifies that a freshly opened daemon pipe is served by the daemon we
/// expect, before the handshake sends anything (F-38).
///
/// A local attacker can create a pipe with the same name before the daemon
/// does. [DaemonPipe] reads the server PID and image path from the kernel;
/// this check refuses anything that is not `nyadesk-net.exe`, and — when the
/// caller knows where the daemon lives — anything outside that exact image.
///
/// Transports without a server identity (Unix sockets) rely on the private
/// runtime directory and pass this check unchanged.
Future<void> verifyDaemonPipeServer(
  DaemonPipeApi pipe, {
  String? expectedExecutable,
}) async {
  final identity = pipe.serverIdentity;
  if (identity == null) return;
  final actual = identity.imagePath;
  final actualName = actual.split(RegExp(r'[\\/]')).last.toLowerCase();
  if (actualName != daemonImageName) {
    throw PipeException(
      'refusing daemon pipe: server process ${identity.pid} runs '
      '"$actual", expected $daemonImageName',
    );
  }
  if (expectedExecutable != null && expectedExecutable.trim().isNotEmpty) {
    final expected = _normaliseExecutable(expectedExecutable);
    if (_normaliseExecutable(actual) != expected) {
      throw PipeException(
        'refusing daemon pipe: server process ${identity.pid} runs '
        '"$actual", expected "$expectedExecutable"',
      );
    }
  }
}

String _normaliseExecutable(String path) {
  var full = path;
  try {
    full = File(path).absolute.path;
  } on Object {
    // Keep the raw string; it will simply not match.
  }
  return full.replaceAll('/', '\\').toLowerCase();
}
