@TestOn('linux || mac-os')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/ipc/pipe_unix.dart';
import 'package:nyadesk_ui/desktop/ipc/wire.dart';

/// Exercises the Unix transport against a real socket pair, so the frame
/// reassembly and write path are proven without the Go daemon.
void main() {
  late Directory dir;
  late String socketPath;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('nyadesk-pipe-test');
    socketPath = '${dir.path}/net.sock';
  });

  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('decodes frames split across socket writes', () async {
    final server = await ServerSocket.bind(
      InternetAddress(socketPath, type: InternetAddressType.unix),
      0,
    );
    addTearDown(server.close);

    final serverSide = Completer<Socket>();
    server.listen((socket) {
      if (!serverSide.isCompleted) serverSide.complete(socket);
    });

    final pipe = await UnixDaemonPipe.connect(
      'default',
      pathOverride: socketPath,
    );
    final raw = await serverSide.future;

    final received = <IpcFrame>[];
    final done = Completer<void>();
    pipe.frames.listen((frame) {
      received.add(frame);
      if (received.length == 2) done.complete();
    });

    final first = encodeFrame(IpcKind.control, Uint8List.fromList([1, 2, 3]));
    final second = encodeFrame(IpcKind.video, Uint8List(120));
    final joined = <int>[...first, ...second];

    // Half a header, then the rest in two uneven chunks: the parser must wait
    // for completion instead of dropping the frame.
    raw.add(joined.sublist(0, 2));
    await raw.flush();
    raw.add(joined.sublist(2, first.length + 7));
    await raw.flush();
    raw.add(joined.sublist(first.length + 7));
    await raw.flush();

    await done.future.timeout(const Duration(seconds: 5));
    expect(received[0].kind, IpcKind.control);
    expect(received[0].payload, [1, 2, 3]);
    expect(received[1].kind, IpcKind.video);
    expect(received[1].payload.length, 120);

    pipe.close();
    raw.destroy();
  });

  test('writes frames the daemon can read back', () async {
    final server = await ServerSocket.bind(
      InternetAddress(socketPath, type: InternetAddressType.unix),
      0,
    );
    addTearDown(server.close);

    final serverSide = Completer<Socket>();
    server.listen((socket) {
      if (!serverSide.isCompleted) serverSide.complete(socket);
    });

    final pipe = await UnixDaemonPipe.connect(
      'default',
      pathOverride: socketPath,
    );
    final raw = await serverSide.future;

    final collected = BytesBuilder();
    final got = Completer<void>();
    raw.listen((chunk) {
      collected.add(chunk);
      if (collected.length >= IpcLimits.headerSize + 4) got.complete();
    });

    await pipe.send(IpcKind.control, Uint8List.fromList([9, 8, 7, 6]));
    await got.future.timeout(const Duration(seconds: 5));

    final bytes = collected.takeBytes();
    final length = bytes[0] | (bytes[1] << 8) | (bytes[2] << 16) | (bytes[3] << 24);
    expect(length, 5, reason: 'length counts the kind byte plus the payload');
    expect(bytes[4], IpcKind.control);
    expect(bytes.sublist(5), [9, 8, 7, 6]);

    pipe.close();
    raw.destroy();
  });

  test('reports a closed pipe instead of hanging', () async {
    final server = await ServerSocket.bind(
      InternetAddress(socketPath, type: InternetAddressType.unix),
      0,
    );
    addTearDown(server.close);

    final serverSide = Completer<Socket>();
    server.listen((socket) {
      if (!serverSide.isCompleted) serverSide.complete(socket);
    });

    final pipe = await UnixDaemonPipe.connect(
      'default',
      pathOverride: socketPath,
    );
    final raw = await serverSide.future;

    final failure = pipe.errors.first;
    raw.destroy();

    final error = await failure.timeout(const Duration(seconds: 5));
    expect(error.toString(), contains('closed'));
  });

  test('socket path falls back to the per-user temp directory', () {
    final path = unixDaemonSocketPath('default');
    expect(path.endsWith('/default/net.sock'), isTrue);
    expect(path.length, lessThanOrEqualTo(maxSocketPathBytes + 'default'.length));
  });
}
