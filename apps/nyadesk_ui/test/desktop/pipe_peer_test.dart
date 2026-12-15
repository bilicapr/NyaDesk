import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/ipc/pipe.dart';
import 'package:nyadesk_ui/desktop/ipc/pipe_api.dart';
import 'package:nyadesk_ui/desktop/ipc/pipe_peer.dart';
import 'package:nyadesk_ui/desktop/ipc/wire.dart';

/// Only the identity matters for [verifyDaemonPipeServer]; nothing is sent.
class _IdentityPipe implements DaemonPipeApi {
  _IdentityPipe(this.serverIdentity);

  @override
  final PipeServerIdentity? serverIdentity;

  @override
  Stream<IpcFrame> get frames => const Stream<IpcFrame>.empty();

  @override
  Stream<Object> get errors => const Stream<Object>.empty();

  @override
  Future<void> send(int kind, List<int> payload) async {}

  @override
  void close() {}
}

void main() {
  group('verifyDaemonPipeServer', () {
    test('transports without a kernel identity pass unchanged', () async {
      // Unix sockets are protected by their private runtime directory and
      // report no server identity.
      await expectLater(
        verifyDaemonPipeServer(
          _IdentityPipe(null),
          expectedExecutable: r'C:\NyaDesk\nyadesk-net.exe',
        ),
        completes,
      );
    });

    test('refuses a pipe server that is not nyadesk-net.exe', () async {
      final pipe = _IdentityPipe(
        const PipeServerIdentity(9001, r'C:\Temp\evil\squatter.exe'),
      );
      try {
        await verifyDaemonPipeServer(pipe);
        fail('an unexpected pipe server must be refused');
      } on PipeException catch (error) {
        expect(error.message, contains('refusing daemon pipe'));
        expect(error.message, contains('9001'));
        expect(error.message, contains(r'C:\Temp\evil\squatter.exe'));
        expect(error.message, contains('expected nyadesk-net.exe'));
      }
    });

    test('accepts nyadesk-net.exe when no exact image is expected', () async {
      await expectLater(
        verifyDaemonPipeServer(
          _IdentityPipe(
            const PipeServerIdentity(42, r'D:\Tools\NYADESK-NET.EXE'),
          ),
        ),
        completes,
      );
    });

    test(
      'accepts the expected image regardless of case and slash style',
      () async {
        await expectLater(
          verifyDaemonPipeServer(
            _IdentityPipe(
              const PipeServerIdentity(42, 'c:/NyaDesk/nyadesk-net.exe'),
            ),
            expectedExecutable: r'C:\NyaDesk\nyadesk-net.exe',
          ),
          completes,
        );
      },
    );

    test('refuses a daemon image from a different directory', () async {
      final pipe = _IdentityPipe(
        const PipeServerIdentity(42, r'C:\Temp\other\nyadesk-net.exe'),
      );
      try {
        await verifyDaemonPipeServer(
          pipe,
          expectedExecutable: r'C:\NyaDesk\nyadesk-net.exe',
        );
        fail('an image outside the expected directory must be refused');
      } on PipeException catch (error) {
        expect(error.message, contains('refusing daemon pipe'));
        expect(error.message, contains('42'));
        expect(error.message, contains(r'C:\Temp\other\nyadesk-net.exe'));
        expect(error.message, contains(r'C:\NyaDesk\nyadesk-net.exe'));
      }
    });
  });

  test('media pipe path is the control path with the -media suffix', () {
    expect(daemonMediaPipePath('work'), '${daemonPipePath('work')}-media');
    expect(daemonPipePath('work'), r'\\.\pipe\nyadesk-net-work');
  });
}
