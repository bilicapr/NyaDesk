import 'dart:io';

import 'pipe.dart';
import 'pipe_api.dart';
import 'pipe_unix.dart';

/// True when a daemon control channel for [profile] is already accepting
/// connections. The Windows probe uses the named-pipe API, the Unix probe
/// dials the runtime socket; both answer the same question.
Future<bool> daemonChannelListening(String profile) {
  if (Platform.isWindows) {
    return Future<bool>.value(daemonPipeListening(profile));
  }
  return _unixListening(unixDaemonSocketPath(profile));
}

Future<bool> _unixListening(String path) async {
  if (!File(path).existsSync()) return false;
  try {
    final socket = await Socket.connect(
      InternetAddress(path, type: InternetAddressType.unix),
      0,
      timeout: const Duration(seconds: 1),
    );
    socket.destroy();
    return true;
  } on Object {
    return false;
  }
}

/// Opens the daemon control channel for [profile] on the running platform.
Future<DaemonPipeApi> connectDaemonPipe(String profile) {
  if (Platform.isWindows) return DaemonPipe.connect(profile);
  return UnixDaemonPipe.connect(profile);
}

/// Opens the daemon media channel for [profile]. The daemon only broadcasts
/// Video/Audio/File frames on this second connection; the control pipe never
/// carries them (see apps/network/internal/ipc/router.go).
Future<DaemonPipeApi> connectDaemonMediaPipe(String profile) {
  if (Platform.isWindows) return DaemonPipe.connect(profile, media: true);
  return UnixDaemonPipe.connect(profile, media: true);
}
