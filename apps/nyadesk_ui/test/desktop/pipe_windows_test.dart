import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/desktop/ipc/pipe.dart';

typedef _CreateNamedPipeNative =
    IntPtr Function(
      Pointer<Utf16> name,
      Uint32 openMode,
      Uint32 pipeMode,
      Uint32 maxInstances,
      Uint32 outBufferSize,
      Uint32 inBufferSize,
      Uint32 defaultTimeout,
      Pointer<Void> security,
    );
typedef _CreateNamedPipeDart =
    int Function(
      Pointer<Utf16> name,
      int openMode,
      int pipeMode,
      int maxInstances,
      int outBufferSize,
      int inBufferSize,
      int defaultTimeout,
      Pointer<Void> security,
    );
typedef _ConnectNamedPipeNative =
    Int32 Function(IntPtr handle, Pointer<_Overlapped> overlapped);
typedef _ConnectNamedPipeDart =
    int Function(int handle, Pointer<_Overlapped> overlapped);
typedef _CloseHandleNative = Int32 Function(IntPtr handle);
typedef _CloseHandleDart = int Function(int handle);
typedef _GetLastErrorNative = Uint32 Function();
typedef _GetLastErrorDart = int Function();

final class _Overlapped extends Struct {
  @UintPtr()
  external int internalField;
  @UintPtr()
  external int internalHigh;
  @Uint32()
  external int offset;
  @Uint32()
  external int offsetHigh;
  @IntPtr()
  external int hEvent;
}

/// Minimal Windows named-pipe server used to exercise the real client.
/// It never reads from the pipe, so a large client write has to block.
class _NamedPipeServer {
  _NamedPipeServer._(this._handle);

  static final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');
  static final _CreateNamedPipeDart _createNamedPipe = _kernel32
      .lookupFunction<_CreateNamedPipeNative, _CreateNamedPipeDart>(
        'CreateNamedPipeW',
      );
  static final _ConnectNamedPipeDart _connectNamedPipe = _kernel32
      .lookupFunction<_ConnectNamedPipeNative, _ConnectNamedPipeDart>(
        'ConnectNamedPipe',
      );
  static final _CloseHandleDart _closeHandle = _kernel32
      .lookupFunction<_CloseHandleNative, _CloseHandleDart>('CloseHandle');
  static final _GetLastErrorDart _getLastError = _kernel32
      .lookupFunction<_GetLastErrorNative, _GetLastErrorDart>('GetLastError');

  final int _handle;
  static int _counter = 0;

  /// Creates a listening duplex byte pipe at [pipeName].
  factory _NamedPipeServer.listen(String pipeName, {int bufferSize = 4096}) {
    const pipeAccessDuplex = 3;
    const fileFlagOverlapped = 0x40000000;
    const pipeUnlimitedInstances = 255;
    final name = pipeName.toNativeUtf16();
    try {
      final handle = _createNamedPipe(
        name,
        pipeAccessDuplex | fileFlagOverlapped,
        0,
        pipeUnlimitedInstances,
        bufferSize,
        bufferSize,
        0,
        nullptr,
      );
      if (handle == -1) {
        fail(
          'CreateNamedPipeW($pipeName) failed: win32 error ${_getLastError()}',
        );
      }
      // Deliberately never freed: the kernel may still reference it until
      // the handle is closed; the process exits at the end of the test.
      final overlapped = calloc<_Overlapped>();
      final connected = _connectNamedPipe(handle, overlapped);
      if (connected == 0) {
        final error = _getLastError();
        // GetLastError over a separate FFI call is not reliable; 0 here
        // means the error slot was lost and the call went pending.
        if (error != 0 &&
            error != 997 /* ERROR_IO_PENDING */ &&
            error != 535 /* ERROR_PIPE_CONNECTED */ ) {
          _closeHandle(handle);
          fail('ConnectNamedPipe failed: win32 error $error');
        }
      }
      return _NamedPipeServer._(handle);
    } finally {
      malloc.free(name);
    }
  }

  void close() {
    _closeHandle(_handle);
  }
}

String _profile(String label) =>
    'test-$label-$pid-${DateTime.now().microsecondsSinceEpoch}-${_NamedPipeServer._counter++}';

void main() {
  group(
    'Windows DaemonPipe',
    () {
      test(
        'reads the kernel-attested server identity from a real pipe',
        () async {
          final profile = _profile('identity');
          final server = _NamedPipeServer.listen(daemonPipePath(profile));
          DaemonPipe? pipe;
          try {
            pipe = await DaemonPipe.connect(
              profile,
              timeout: const Duration(seconds: 5),
            );
            final identity = pipe.serverIdentity;
            expect(identity, isNotNull);
            expect(identity.pid, pid);
            expect(identity.imagePath, isNotEmpty);
            final actualName = identity.imagePath
                .split(RegExp(r'[\\/]'))
                .last
                .toLowerCase();
            final ownName = Platform.resolvedExecutable
                .split(RegExp(r'[\\/]'))
                .last
                .toLowerCase();
            expect(actualName, ownName);
            expect(File(identity.imagePath).existsSync(), isTrue);
          } finally {
            pipe?.close();
            server.close();
          }
        },
      );

      test('opens the -media pipe when media is requested', () async {
        final profile = _profile('media');
        final server = _NamedPipeServer.listen(daemonMediaPipePath(profile));
        DaemonPipe? pipe;
        try {
          pipe = await DaemonPipe.connect(
            profile,
            media: true,
            timeout: const Duration(seconds: 5),
          );
          expect(pipe.serverIdentity.pid, pid);
        } finally {
          pipe?.close();
          server.close();
        }
      });

      test('a write to a server that never reads times out, is canceled, and '
          'later writes are refused without reusing the buffer', () async {
        final profile = _profile('blocked-write');
        final server = _NamedPipeServer.listen(daemonPipePath(profile));
        DaemonPipe? pipe;
        try {
          pipe = await DaemonPipe.connect(
            profile,
            timeout: const Duration(seconds: 5),
          );
          // Far more than any named-pipe quota: WriteFile must go pending.
          final payload = Uint8List(4 * 1024 * 1024);
          final stopwatch = Stopwatch()..start();
          try {
            await pipe.send(1, payload);
            fail('the blocked write must not succeed');
          } on PipeException catch (error) {
            stopwatch.stop();
            expect(error.message, contains('write did not complete within'));
            expect(error.message, contains('canceled'));
            expect(error.message, contains('drained=true'));
            // The overlapped wait is 3000ms; cancellation is immediate.
            expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(2800));
          }
          try {
            await pipe.send(1, const [1, 2, 3]);
            fail('a writer that failed must refuse later frames');
          } on PipeException catch (error) {
            expect(
              error.message,
              contains('stopped after an earlier write failure'),
            );
          }
          pipe.close();
          // Give both worker isolates time to observe the cancellation and
          // exit; a premature free would surface as a crash or access
          // violation in this test process.
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect(() => pipe!.send(1, const [1]), throwsA(isA<PipeException>()));
        } finally {
          pipe?.close();
          server.close();
        }
      }, timeout: const Timeout(Duration(seconds: 40)));
    },
    skip: !Platform.isWindows ? 'Windows named pipes only' : false,
  );
}
