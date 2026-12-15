import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'pipe_api.dart';
import 'wire.dart';

// Win32 named-pipe client for the Go daemon's control pipe.
//
// The daemon creates the instance through go-winio with FILE_FLAG_OVERLAPPED,
// but that flag describes the *server's* handle: a client has to ask for the
// same mode itself when it calls CreateFileW. Opening without it yields a
// synchronous handle, Windows serialises I/O on a synchronous file object, and
// the blocking ReadFile in the reader isolate then holds the handle: the
// handshake write never reaches the daemon, the daemon drops the peer after its
// 5s read deadline, and WriteFile only returns once that deadline expired — with
// the lead isolate parked inside it the whole time, which is exactly when
// Windows paints "not responding" over the window.
const int _genericRead = 0x80000000;
const int _genericWrite = 0x40000000;
// FILE_FLAG_OVERLAPPED shares the numeric value of _genericWrite; they are
// different parameters of CreateFileW and must not be conflated.
const int _fileFlagOverlapped = 0x40000000;
const int _openExisting = 3;
const int _invalidHandle = -1;
const int _errorFileNotFound = 2;
const int _errorSemTimeout = 121;
const int _errorIoPending = 997;
const int _errorIoIncomplete = 996;
const int _waitObject0 = 0;
// A write may legitimately queue behind the daemon's next read, but it must not
// park the lead isolate forever: after this the pipe is treated as dead.
const int _writeWaitMs = 3000;
// After CancelIoEx the kernel still owns the request until it reports the
// cancellation through the event. This bounds that final drain wait.
const int _writeCancelWaitMs = 2000;
// PROCESS_QUERY_LIMITED_INFORMATION (Vista+): enough to read the image path.
const int _processQueryLimitedInformation = 0x1000;
// Guard for the acknowledgement itself: a writer isolate that died without
// answering must not leave the caller's future pending forever.
const Duration _writeAckTimeout = Duration(seconds: 6);

typedef _CreateFileNative =
    IntPtr Function(
      Pointer<Utf16>,
      Uint32,
      Uint32,
      Pointer<Void>,
      Uint32,
      Uint32,
      IntPtr,
    );
typedef _CreateFileDart =
    int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int);

typedef _ReadFileNative =
    Int32 Function(
      IntPtr,
      Pointer<Uint8>,
      Uint32,
      Pointer<Uint32>,
      Pointer<_Overlapped>,
    );
typedef _ReadFileDart =
    int Function(
      int,
      Pointer<Uint8>,
      int,
      Pointer<Uint32>,
      Pointer<_Overlapped>,
    );

typedef _WriteFileNative =
    Int32 Function(
      IntPtr,
      Pointer<Uint8>,
      Uint32,
      Pointer<Uint32>,
      Pointer<_Overlapped>,
    );
typedef _WriteFileDart =
    int Function(
      int,
      Pointer<Uint8>,
      int,
      Pointer<Uint32>,
      Pointer<_Overlapped>,
    );

typedef _GetOverlappedNative =
    Int32 Function(IntPtr, Pointer<_Overlapped>, Pointer<Uint32>, Int32);
typedef _GetOverlappedDart =
    int Function(int, Pointer<_Overlapped>, Pointer<Uint32>, int);

typedef _CreateEventNative =
    IntPtr Function(Pointer<Void>, Int32, Int32, Pointer<Utf16>);
typedef _CreateEventDart =
    int Function(Pointer<Void>, int, int, Pointer<Utf16>);

typedef _CloseHandleNative = Int32 Function(IntPtr);
typedef _CloseHandleDart = int Function(int);

typedef _WaitSingleNative = Uint32 Function(IntPtr, Uint32);
typedef _WaitSingleDart = int Function(int, int);

typedef _CancelIoNative = Int32 Function(IntPtr, Pointer<_Overlapped>);
typedef _CancelIoDart = int Function(int, Pointer<_Overlapped>);

typedef _WaitNamedPipeNative = Int32 Function(Pointer<Utf16>, Uint32);
typedef _WaitNamedPipeDart = int Function(Pointer<Utf16>, int);

typedef _GetLastErrorNative = Uint32 Function();
typedef _GetLastErrorDart = int Function();

typedef _GetNamedPipeServerProcessIdNative =
    Int32 Function(IntPtr, Pointer<Uint32>);
typedef _GetNamedPipeServerProcessIdDart = int Function(int, Pointer<Uint32>);

typedef _OpenProcessNative = IntPtr Function(Uint32, Int32, Uint32);
typedef _OpenProcessDart = int Function(int, int, int);

typedef _QueryFullProcessImageNameNative =
    Int32 Function(IntPtr, Uint32, Pointer<Uint16>, Pointer<Uint32>);
typedef _QueryFullProcessImageNameDart =
    int Function(int, int, Pointer<Uint16>, Pointer<Uint32>);

/// A live connection to the Go daemon's control pipe.
final class DaemonPipe implements DaemonPipeApi {
  DaemonPipe._(
    this._handle,
    this._frames,
    this._receivePort,
    this._errors,
    this._closeHandle,
    this._cancelIo,
    this._server,
  );

  final int _handle;
  final PipeServerIdentity _server;
  final StreamController<IpcFrame> _frames;
  final ReceivePort _receivePort;
  final StreamController<Object> _errors;
  // Resolved once per pipe: a symbol lookup on every close is pure waste.
  final _CloseHandleDart _closeHandle;
  final _CancelIoDart _cancelIo;
  // Writes run in a worker isolate (see _writerMain). The lead isolate only
  // enqueues the frame and waits for the ack, so no blocking Win32 call can ever
  // park the event loop that paints the window.
  SendPort? _writerPort;
  int _writeSeq = 0;
  final Map<int, Completer<void>> _writes = {};
  bool _closed = false;

  /// Frames arriving from the daemon, in wire order.
  @override
  Stream<IpcFrame> get frames => _frames.stream;

  /// Terminal transport failures (the reader stops after the first one).
  @override
  Stream<Object> get errors => _errors.stream;

  /// PID and image path of the process that owns the server end of this pipe,
  /// read from the kernel handle before a single byte is exchanged.
  @override
  PipeServerIdentity get serverIdentity => _server;

  static Future<DaemonPipe> connect(
    String profile, {
    Duration timeout = const Duration(seconds: 15),
    bool media = false,
  }) async {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final createFile = kernel32
        .lookupFunction<_CreateFileNative, _CreateFileDart>('CreateFileW');
    final waitNamedPipe = kernel32
        .lookupFunction<_WaitNamedPipeNative, _WaitNamedPipeDart>(
          'WaitNamedPipeW',
        );
    final getLastError = kernel32
        .lookupFunction<_GetLastErrorNative, _GetLastErrorDart>('GetLastError');
    final closeHandle = kernel32
        .lookupFunction<_CloseHandleNative, _CloseHandleDart>('CloseHandle');
    final cancelIo = kernel32.lookupFunction<_CancelIoNative, _CancelIoDart>(
      'CancelIoEx',
    );

    final path = media ? daemonMediaPipePath(profile) : daemonPipePath(profile);
    final deadline = DateTime.now().add(timeout);
    var lastError = 0;

    while (DateTime.now().isBefore(deadline)) {
      final name = path.toNativeUtf16();
      final handle = createFile(
        name,
        _genericRead | _genericWrite,
        0,
        nullptr,
        _openExisting,
        _fileFlagOverlapped,
        0,
      );
      malloc.free(name);

      if (handle != _invalidHandle) {
        final PipeServerIdentity identity;
        try {
          identity = _namedPipeServerIdentity(
            handle,
            getLastError,
            closeHandle,
          );
        } on Object {
          closeHandle(handle);
          rethrow;
        }
        final receivePort = ReceivePort();
        final frames = StreamController<IpcFrame>.broadcast();
        final errors = StreamController<Object>.broadcast();
        final pipe = DaemonPipe._(
          handle,
          frames,
          receivePort,
          errors,
          closeHandle,
          cancelIo,
          identity,
        );

        receivePort.listen((message) {
          if (message is (int, TransferableTypedData)) {
            final (kind, data) = message;
            frames.add(IpcFrame(kind, data.materialize().asUint8List()));
            return;
          }
          if (message is (int, bool, String?)) {
            // Acknowledgement from the writer isolate: the frame is on the wire
            // (or the write failed and the caller must see it).
            final (id, ok, failure) = message;
            final completer = pipe._writes.remove(id);
            if (completer == null || completer.isCompleted) return;
            if (ok) {
              completer.complete();
            } else {
              completer.completeError(PipeException(failure ?? 'write failed'));
            }
            return;
          }
          if (message == null) {
            // The reader isolate returned: the daemon closed the pipe.
            if (!errors.isClosed) {
              errors.add(const PipeException('daemon closed the control pipe'));
            }
            pipe.close();
            return;
          }
          if (message is String) {
            if (!errors.isClosed) errors.add(PipeException(message));
            pipe.close();
            return;
          }
          if (message is List && message.isNotEmpty) {
            if (!errors.isClosed) errors.add(PipeException('$message'));
            pipe.close();
          }
        });

        await Isolate.spawn(
          _readerMain,
          _ReaderArgs(handle, receivePort.sendPort, path),
          debugName: 'nyadesk-pipe-reader',
          onExit: receivePort.sendPort,
          onError: receivePort.sendPort,
        );

        final writerBoot = ReceivePort();
        SendPort? writerPort;
        try {
          await Isolate.spawn(
            _writerMain,
            _WriterArgs(handle, writerBoot.sendPort),
            debugName: 'nyadesk-pipe-writer',
          );
          final ready = await writerBoot.first.timeout(
            const Duration(seconds: 5),
          );
          if (ready is SendPort) writerPort = ready;
        } on Object {
          // Fall through: a pipe without a writer cannot handshake.
        }
        writerBoot.close();
        if (writerPort == null) {
          pipe.close();
          throw const PipeException('pipe writer did not start');
        }
        pipe._writerPort = writerPort;
        return pipe;
      }

      lastError = getLastError();
      // 0 means the thread's last error was lost across the FFI boundary, not a
      // real result: keep polling instead of failing the start.
      if (lastError != 0 &&
          lastError != _errorFileNotFound &&
          lastError != _errorSemTimeout) {
        break;
      }
      // The daemon may still be starting; wait for an instance like the Qt
      // client's attach timeout does.
      final waitName = path.toNativeUtf16();
      waitNamedPipe(waitName, 250);
      malloc.free(waitName);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    throw PipeException(
      'could not open $path (win32 error $lastError)',
      lastError,
    );
  }

  /// Queues one frame for the writer isolate and completes once it is on the
  /// wire. Nothing here enters a Win32 wait, so a daemon that stops reading can
  /// never park the isolate that paints the window.
  @override
  Future<void> send(int kind, List<int> payload) {
    if (_closed) {
      return Future<void>.error(const PipeException('pipe is closed'));
    }
    final writer = _writerPort;
    if (writer == null) {
      return Future<void>.error(
        const PipeException('pipe writer is not running'),
      );
    }
    final id = ++_writeSeq;
    final completer = Completer<void>();
    _writes[id] = completer;
    writer.send(
      _WriterRequest(
        id,
        kind,
        TransferableTypedData.fromList([Uint8List.fromList(payload)]),
        _receivePort.sendPort,
      ),
    );
    return completer.future.timeout(
      _writeAckTimeout,
      onTimeout: () {
        _writes.remove(id);
        throw const PipeException('write acknowledgement timed out');
      },
    );
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    // Cancel first: the reader and writer isolates are parked inside an
    // overlapped wait, and closing the handle underneath them would let the
    // kernel complete into buffers they are about to free.
    _cancelIo(_handle, nullptr);
    _closeHandle(_handle);
    _writerPort?.send(null);
    _writerPort = null;
    final pending = List<Completer<void>>.of(_writes.values);
    _writes.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) {
        completer.completeError(const PipeException('pipe is closed'));
      }
    }
    _receivePort.close();
    unawaited(_frames.close());
    unawaited(_errors.close());
  }
}

final class PipeException implements Exception {
  const PipeException(this.message, [this.win32Error]);

  final String message;
  final int? win32Error;

  @override
  String toString() => 'PipeException: $message';
}

/// Control pipe the daemon for [profile] listens on.
String daemonPipePath(String profile) => r'\\.\pipe\nyadesk-net-' + profile;

/// Media pipe the daemon for [profile] broadcasts Video/Audio/File frames on.
/// Must match `daemonPipePath(profile)+"-media"` in the Go daemon.
String daemonMediaPipePath(String profile) =>
    '${daemonPipePath(profile)}-media';

/// Asks the kernel which process owns the server end of [handle] and where its
/// image lives. A client can lie about nothing here: the PID comes from the
/// pipe object itself, and the image path from that process's token.
PipeServerIdentity _namedPipeServerIdentity(
  int handle,
  _GetLastErrorDart getLastError,
  _CloseHandleDart closeHandle,
) {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final getServerPid = kernel32
      .lookupFunction<
        _GetNamedPipeServerProcessIdNative,
        _GetNamedPipeServerProcessIdDart
      >('GetNamedPipeServerProcessId');
  final openProcess = kernel32
      .lookupFunction<_OpenProcessNative, _OpenProcessDart>('OpenProcess');
  final queryImage = kernel32
      .lookupFunction<
        _QueryFullProcessImageNameNative,
        _QueryFullProcessImageNameDart
      >('QueryFullProcessImageNameW');

  final pid = calloc<Uint32>();
  try {
    if (getServerPid(handle, pid) == 0) {
      throw PipeException(
        'cannot identify the daemon pipe server (win32 error ${getLastError()})',
        getLastError(),
      );
    }
    final process = openProcess(_processQueryLimitedInformation, 0, pid.value);
    if (process == 0) {
      final error = getLastError();
      throw PipeException(
        'cannot open daemon process ${pid.value} to verify its image '
        '(win32 error $error)',
        error,
      );
    }
    try {
      const capacity = 32768;
      final buffer = calloc<Uint16>(capacity);
      final size = calloc<Uint32>()..value = capacity;
      try {
        if (queryImage(process, 0, buffer, size) == 0) {
          final error = getLastError();
          throw PipeException(
            'cannot read the image path of daemon process ${pid.value} '
            '(win32 error $error)',
            error,
          );
        }
        return PipeServerIdentity(
          pid.value,
          buffer.cast<Utf16>().toDartString(length: size.value),
        );
      } finally {
        calloc.free(buffer);
        calloc.free(size);
      }
    } finally {
      closeHandle(process);
    }
  } finally {
    calloc.free(pid);
  }
}

/// Whether a daemon already has the pipe listening.
///
/// Uses `WaitNamedPipeW` with a zero timeout: unlike opening the pipe it never
/// takes a connection, so probing cannot make a live daemon think its UI
/// attached and then left.
bool daemonPipeListening(String profile) {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final wait = kernel32
      .lookupFunction<_WaitNamedPipeNative, _WaitNamedPipeDart>(
        'WaitNamedPipeW',
      );
  final name = daemonPipePath(profile).toNativeUtf16();
  final connected = wait(name, 0);
  malloc.free(name);
  return connected != 0;
}

final class _ReaderArgs {
  const _ReaderArgs(this.handle, this.port, this.path);

  final int handle;
  final SendPort port;
  final String path;
}

final class _WriterArgs {
  const _WriterArgs(this.handle, this.boot);

  final int handle;
  final SendPort boot;
}

/// One queued frame. The payload travels as transferable bytes so a large input
/// batch is not copied on the way in.
final class _WriterRequest {
  const _WriterRequest(this.id, this.kind, this.payload, this.reply);

  final int id;
  final int kind;
  final TransferableTypedData payload;
  final SendPort reply;
}

/// Owns every write to the pipe.
///
/// A dedicated isolate keeps WriteFile and its event wait off the UI thread;
/// requests arrive in order, so frames reach the daemon in the same order a
/// synchronous send loop would produce. A `null` request releases the isolate.
void _writerMain(_WriterArgs args) {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final writeFile = kernel32.lookupFunction<_WriteFileNative, _WriteFileDart>(
    'WriteFile',
  );
  final getOverlapped = kernel32
      .lookupFunction<_GetOverlappedNative, _GetOverlappedDart>(
        'GetOverlappedResult',
      );
  final getLastError = kernel32
      .lookupFunction<_GetLastErrorNative, _GetLastErrorDart>('GetLastError');
  final createEvent = kernel32
      .lookupFunction<_CreateEventNative, _CreateEventDart>('CreateEventW');
  final waitForSingleObject = kernel32
      .lookupFunction<_WaitSingleNative, _WaitSingleDart>(
        'WaitForSingleObject',
      );
  final closeHandle = kernel32
      .lookupFunction<_CloseHandleNative, _CloseHandleDart>('CloseHandle');
  final cancelIo = kernel32.lookupFunction<_CancelIoNative, _CancelIoDart>(
    'CancelIoEx',
  );

  final requests = ReceivePort();
  args.boot.send(requests.sendPort);
  // Once a write fails or times out the stream is out of sync: every later
  // request (the pipe stays open for reads) is refused instead of risking a
  // second write on a broken channel.
  var stopped = false;
  // Set when even the cancellation could not be confirmed. The kernel may
  // still own that request's memory, so it is deliberately leaked instead of
  // being freed or reused underneath it.
  var abandoned = false;

  requests.listen((message) {
    if (message == null) {
      requests.close();
      return;
    }
    if (message is! _WriterRequest) return;
    if (stopped) {
      message.reply.send((
        message.id,
        false,
        'pipe writer stopped after an earlier write failure',
      ));
      return;
    }

    String? failure;
    final frame = encodeFrame(
      message.kind,
      message.payload.materialize().asUint8List(),
    );
    // Each request owns its buffer, OVERLAPPED and event. Nothing is reused:
    // a timed-out request can never race a later write through shared state.
    final buffer = malloc<Uint8>(frame.length);
    final overlapped = calloc<_Overlapped>();
    final written = calloc<Uint32>();
    final event = createEvent(nullptr, 1, 0, nullptr);
    overlapped.ref.hEvent = event;
    try {
      buffer.asTypedList(frame.length).setRange(0, frame.length, frame);
      var offset = 0;
      while (offset < frame.length) {
        written.value = 0;
        final ok = writeFile(
          args.handle,
          buffer + offset,
          frame.length - offset,
          written,
          overlapped,
        );
        // Same rule as the reader: the overlapped result, not the thread's last
        // error, says whether the write is still in flight.
        if (ok == 0 &&
            getOverlapped(args.handle, overlapped, written, 0) == 0) {
          final error = getLastError();
          if (error != _errorIoIncomplete &&
              error != _errorIoPending &&
              error != 0) {
            failure =
                'write failed (win32 error $error, '
                'want=${frame.length - offset}, handle=${args.handle}, '
                'written=${written.value})';
            stopped = true;
            break;
          }
          final signalled = waitForSingleObject(event, _writeWaitMs);
          final completed =
              signalled == _waitObject0 &&
              getOverlapped(args.handle, overlapped, written, 0) != 0;
          if (!completed) {
            // The kernel still owns the request. Ask for exactly this
            // OVERLAPPED to be canceled, then wait until it reports the
            // cancellation on the request's own event. Only a confirmed
            // completion lets the finally block release the memory below.
            final cancelOk = cancelIo(args.handle, overlapped);
            final cancelError = cancelOk == 0 ? getLastError() : 0;
            final drained =
                waitForSingleObject(event, _writeCancelWaitMs) == _waitObject0;
            final finalResult = getOverlapped(
              args.handle,
              overlapped,
              written,
              0,
            );
            final completionError = getLastError();
            final stillPending =
                finalResult == 0 &&
                (completionError == _errorIoPending ||
                    completionError == _errorIoIncomplete);
            if (!drained || stillPending) abandoned = true;
            failure =
                'write did not complete within ${_writeWaitMs}ms and was '
                'canceled (win32 error $completionError, '
                'cancel=${cancelOk == 0 ? 'failed $cancelError' : 'requested'}, '
                'signalled=$signalled, drained=$drained, handle=${args.handle})';
            stopped = true;
            break;
          }
        }
        if (written.value <= 0) {
          failure = 'write made no progress';
          stopped = true;
          break;
        }
        offset += written.value;
      }
    } on Object catch (error) {
      failure = 'writer crashed: $error';
      stopped = true;
    } finally {
      if (!abandoned) {
        malloc.free(buffer);
        calloc.free(written);
        calloc.free(overlapped);
        closeHandle(event);
      }
    }
    message.reply.send((message.id, failure == null, failure));
  });
}

/// Blocks on [ReadFile] inside a worker isolate so the UI isolate never stalls
/// on a quiet pipe. Reads are byte-exact: a partial read keeps looping.
void _readerMain(_ReaderArgs args) {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final readFile = kernel32.lookupFunction<_ReadFileNative, _ReadFileDart>(
    'ReadFile',
  );
  final createEvent = kernel32
      .lookupFunction<_CreateEventNative, _CreateEventDart>('CreateEventW');
  final getOverlapped = kernel32
      .lookupFunction<_GetOverlappedNative, _GetOverlappedDart>(
        'GetOverlappedResult',
      );
  final getLastError = kernel32
      .lookupFunction<_GetLastErrorNative, _GetLastErrorDart>('GetLastError');

  final header = malloc<Uint8>(IpcLimits.headerSize);
  final read = calloc<Uint32>();
  final overlapped = calloc<_Overlapped>();
  final event = createEvent(nullptr, 1, 0, nullptr);
  overlapped.ref.hEvent = event;

  var lastReadError = 0;

  /// Returns bytes read, 0 when the daemon closed the pipe, or -1 on error.
  int pump(int handle, Pointer<Uint8> destination, int length) {
    read.value = 0;
    overlapped.ref.offset = 0;
    overlapped.ref.offsetHigh = 0;
    final ok = readFile(handle, destination, length, read, overlapped);
    if (ok == 0) {
      // The overlapped result — not GetLastError — decides what happened.
      // Reading the thread's last error straight after an FFI call is not
      // reliable: the isolate can be rescheduled onto another thread between the
      // two calls, and that thread's last-error slot still holds 0, so a read
      // that is merely pending looks like a fatal failure with error 0 and the
      // reader tears the pipe down.
      if (getOverlapped(handle, overlapped, read, 0) == 0) {
        final error = getLastError();
        if (error != _errorIoIncomplete &&
            error != _errorIoPending &&
            error != 0) {
          lastReadError = error;
          return -1;
        }
        if (getOverlapped(handle, overlapped, read, 1) == 0) {
          lastReadError = getLastError();
          return -1;
        }
      }
    }
    return read.value;
  }

  try {
    while (true) {
      var offset = 0;
      var broken = false;
      while (offset < IpcLimits.headerSize) {
        final got = pump(
          args.handle,
          header + offset,
          IpcLimits.headerSize - offset,
        );
        if (got <= 0) {
          broken = true;
          break;
        }
        offset += got;
      }
      if (broken) {
        if (lastReadError != 0) {
          args.port.send('read failed win32=$lastReadError');
        }
        break;
      }

      final view = header.asTypedList(IpcLimits.headerSize);
      final total =
          view[0] | (view[1] << 8) | (view[2] << 16) | (view[3] << 24);
      final kind = view[4];
      if (total < 1 || total > IpcLimits.maxFrame) {
        args.port.send('protocol: bad frame length $total');
        break;
      }

      final payloadLength = total - 1;
      final payload = Uint8List(payloadLength);
      if (payloadLength > 0) {
        final buffer = malloc<Uint8>(payloadLength);
        var done = 0;
        var failed = false;
        while (done < payloadLength) {
          final got = pump(args.handle, buffer + done, payloadLength - done);
          if (got <= 0) {
            failed = true;
            break;
          }
          done += got;
        }
        if (failed) {
          malloc.free(buffer);
          break;
        }
        payload.setRange(0, payloadLength, buffer.asTypedList(payloadLength));
        malloc.free(buffer);
      }

      args.port.send((kind, TransferableTypedData.fromList([payload])));
    }
  } on Object catch (error, stack) {
    args.port.send('reader crashed: $error\n$stack');
  } finally {
    malloc.free(header);
    malloc.free(read);
    calloc.free(overlapped);
    kernel32.lookupFunction<_CloseHandleNative, _CloseHandleDart>(
      'CloseHandle',
    )(event);
  }
}

/// Win32 `OVERLAPPED`. The two `ULONG_PTR` fields are pointer sized, so the
/// struct is 32 bytes on x64 and 20 on x86.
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
