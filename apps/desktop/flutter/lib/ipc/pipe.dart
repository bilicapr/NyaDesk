import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'pipe_api.dart';
import 'wire.dart';

// Win32 named-pipe client for the Go daemon's control pipe.
//
// The daemon creates the instance through go-winio, which opens it with
// FILE_FLAG_OVERLAPPED. A client handle inherits that mode, so every read and
// write here carries an OVERLAPPED structure and waits on its event; calling
// ReadFile with a NULL lpOverlapped on such a handle fails with
// ERROR_IO_PENDING and looks exactly like "the daemon closed the pipe".
const int _genericRead = 0x80000000;
const int _genericWrite = 0x40000000;
const int _openExisting = 3;
const int _invalidHandle = -1;
const int _errorFileNotFound = 2;
const int _errorSemTimeout = 121;
const int _errorIoPending = 997;
const int _waitObject0 = 0;
// A write may legitimately queue behind the daemon's next read, but it must not
// park the lead isolate forever: after this the pipe is treated as dead.
const int _writeWaitMs = 3000;

typedef _CreateFileNative = IntPtr Function(
    Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr);
typedef _CreateFileDart = int Function(
    Pointer<Utf16>, int, int, Pointer<Void>, int, int, int);

typedef _ReadFileNative = Int32 Function(
    IntPtr, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<_Overlapped>);
typedef _ReadFileDart = int Function(
    int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<_Overlapped>);

typedef _WriteFileNative = Int32 Function(
    IntPtr, Pointer<Uint8>, Uint32, Pointer<Uint32>, Pointer<_Overlapped>);
typedef _WriteFileDart = int Function(
    int, Pointer<Uint8>, int, Pointer<Uint32>, Pointer<_Overlapped>);

typedef _GetOverlappedNative = Int32 Function(
    IntPtr, Pointer<_Overlapped>, Pointer<Uint32>, Int32);
typedef _GetOverlappedDart = int Function(int, Pointer<_Overlapped>,
    Pointer<Uint32>, int);

typedef _CreateEventNative = IntPtr Function(
    Pointer<Void>, Int32, Int32, Pointer<Utf16>);
typedef _CreateEventDart = int Function(
    Pointer<Void>, int, int, Pointer<Utf16>);

typedef _CloseHandleNative = Int32 Function(IntPtr);
typedef _CloseHandleDart = int Function(int);

typedef _WaitSingleNative = Uint32 Function(IntPtr, Uint32);
typedef _WaitSingleDart = int Function(int, int);

typedef _WaitNamedPipeNative = Int32 Function(Pointer<Utf16>, Uint32);
typedef _WaitNamedPipeDart = int Function(Pointer<Utf16>, int);

typedef _FileTypeNative = Uint32 Function(IntPtr);
typedef _FileTypeDart = int Function(int);

typedef _GetLastErrorNative = Uint32 Function();
typedef _GetLastErrorDart = int Function();

/// A live connection to the Go daemon's control pipe.
final class DaemonPipe implements DaemonPipeApi {
  DaemonPipe._(this._handle, this._frames, this._receivePort, this._errors,
      this._writeFile, this._getOverlapped, this._getLastError, this._getFileType,
      this._closeHandle, this._createEvent, this._waitForSingleObject);

  final int _handle;
  final StreamController<IpcFrame> _frames;
  final ReceivePort _receivePort;
  final StreamController<Object> _errors;
  // Resolved once per pipe: looking the symbol up on every write both wastes
  // work and (on AOT) churns trampolines while the UI isolate is mid-frame.
  final _WriteFileDart _writeFile;
  final _GetOverlappedDart _getOverlapped;
  final _GetLastErrorDart _getLastError;
  final _FileTypeDart _getFileType;
  final _CloseHandleDart _closeHandle;
  final _CreateEventDart _createEvent;
  final _WaitSingleDart _waitForSingleObject;
  bool _closed = false;

  /// Frames arriving from the daemon, in wire order.
  @override
  Stream<IpcFrame> get frames => _frames.stream;

  /// Terminal transport failures (the reader stops after the first one).
  @override
  Stream<Object> get errors => _errors.stream;

  static Future<DaemonPipe> connect(
    String profile, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final kernel32 = DynamicLibrary.open('kernel32.dll');
    final createFile = kernel32.lookupFunction<_CreateFileNative,
        _CreateFileDart>('CreateFileW');
    final waitNamedPipe = kernel32.lookupFunction<_WaitNamedPipeNative,
        _WaitNamedPipeDart>('WaitNamedPipeW');
    final getLastError =
        kernel32.lookupFunction<_GetLastErrorNative, _GetLastErrorDart>(
            'GetLastError');
    final writeFile =
        kernel32.lookupFunction<_WriteFileNative, _WriteFileDart>('WriteFile');
    final getOverlapped = kernel32.lookupFunction<_GetOverlappedNative,
        _GetOverlappedDart>('GetOverlappedResult');
    final getFileType = kernel32
        .lookupFunction<_FileTypeNative, _FileTypeDart>('GetFileType');
    final closeHandle = kernel32
        .lookupFunction<_CloseHandleNative, _CloseHandleDart>('CloseHandle');
    final createEvent = kernel32
        .lookupFunction<_CreateEventNative, _CreateEventDart>('CreateEventW');
    final waitForSingleObject = kernel32.lookupFunction<_WaitSingleNative,
        _WaitSingleDart>('WaitForSingleObject');

    final path = daemonPipePath(profile);
    final deadline = DateTime.now().add(timeout);
    var lastError = 0;

    while (DateTime.now().isBefore(deadline)) {
      final name = path.toNativeUtf16();
      final handle = createFile(
          name, _genericRead | _genericWrite, 0, nullptr, _openExisting, 0, 0);
      malloc.free(name);

      if (handle != _invalidHandle) {
        final receivePort = ReceivePort();
        final frames = StreamController<IpcFrame>.broadcast();
        final errors = StreamController<Object>.broadcast();
        final pipe = DaemonPipe._(handle, frames, receivePort, errors, writeFile,
            getOverlapped, getLastError, getFileType, closeHandle, createEvent,
            waitForSingleObject);

        receivePort.listen((message) {
          if (message is (int, TransferableTypedData)) {
            final (kind, data) = message;
            frames.add(IpcFrame(kind, data.materialize().asUint8List()));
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

        final skipReader = false;
        if (!skipReader) {
          await Isolate.spawn(
            _readerMain,
            _ReaderArgs(handle, receivePort.sendPort, path),
            debugName: 'nyadesk-pipe-reader',
            onExit: receivePort.sendPort,
            onError: receivePort.sendPort,
          );
        }
        return pipe;
      }

      lastError = getLastError();
      if (lastError != _errorFileNotFound && lastError != _errorSemTimeout) {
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

  /// Writes one frame to the daemon. Throws [PipeException] when the pipe is
  /// gone so callers can surface a reconnectable state instead of hanging.
  @override
  Future<void> send(int kind, List<int> payload) async {
    if (_closed) {
      throw const PipeException('pipe is closed');
    }
    final frame = encodeFrame(kind, payload);
    final buffer = malloc<Uint8>(frame.length);
    final written = malloc<Uint32>();
    final overlapped = calloc<_Overlapped>();
    final event = _createEvent(nullptr, 1, 0, nullptr);
    overlapped.ref.hEvent = event;
    try {
      buffer.asTypedList(frame.length).setRange(0, frame.length, frame);
      var offset = 0;
      while (offset < frame.length) {
        written.value = 0;
        final ok = _writeFile(
            _handle, buffer + offset, frame.length - offset, written, overlapped);
        if (ok == 0) {
          final error = _getLastError();
          if (error == _errorIoPending) {
            // A bounded wait: the lead isolate must never park forever on a
            // daemon that stopped reading, or the window freezes with no frame
            // and no error.
            final signalled = _waitForSingleObject(event, _writeWaitMs);
            if (signalled == _waitObject0 &&
                _getOverlapped(_handle, overlapped, written, 0) != 0 &&
                written.value > 0) {
              offset += written.value;
              continue;
            }
          }
          throw PipeException(
              'write failed (win32 error $error, ok=$ok, want=${frame.length - offset}, '
              'handle=$_handle, fileType=${_getFileType(_handle)}, written=${written.value})',
              error);
        }
        final count = written.value;
        if (count <= 0) {
          throw const PipeException('write made no progress');
        }
        offset += count;
      }
    } finally {
      _closeHandle(event);
      malloc.free(buffer);
      malloc.free(written);
      calloc.free(overlapped);
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _closeHandle(_handle);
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

/// Whether a daemon already has the pipe listening.
///
/// Uses `WaitNamedPipeW` with a zero timeout: unlike opening the pipe it never
/// takes a connection, so probing cannot make a live daemon think its UI
/// attached and then left.
bool daemonPipeListening(String profile) {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final wait = kernel32.lookupFunction<_WaitNamedPipeNative,
      _WaitNamedPipeDart>('WaitNamedPipeW');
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

/// Blocks on [ReadFile] inside a worker isolate so the UI isolate never stalls
/// on a quiet pipe. Reads are byte-exact: a partial read keeps looping.
void _readerMain(_ReaderArgs args) {
  final kernel32 = DynamicLibrary.open('kernel32.dll');
  final readFile =
      kernel32.lookupFunction<_ReadFileNative, _ReadFileDart>('ReadFile');
  final createEvent = kernel32
      .lookupFunction<_CreateEventNative, _CreateEventDart>('CreateEventW');
  final getOverlapped = kernel32.lookupFunction<_GetOverlappedNative,
      _GetOverlappedDart>('GetOverlappedResult');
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
      final error = getLastError();
      if (error != _errorIoPending) {
        lastReadError = error;
        return -1;
      }
      final waited = getOverlapped(handle, overlapped, read, 1);
      if (waited == 0) {
        lastReadError = getLastError();
        return -1;
      }
    }
    return read.value;
  }

  try {
    while (true) {
      var offset = 0;
      var broken = false;
      while (offset < IpcLimits.headerSize) {
        final got =
            pump(args.handle, header + offset, IpcLimits.headerSize - offset);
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
      final total = view[0] | (view[1] << 8) | (view[2] << 16) | (view[3] << 24);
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
          final got =
              pump(args.handle, buffer + done, payloadLength - done);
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
        'CloseHandle')(event);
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
