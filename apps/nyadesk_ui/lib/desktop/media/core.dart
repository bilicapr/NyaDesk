import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Outcome of the most recent [VideoDecoder.decode] call.
///
/// Mirrors the Rust FFI contract (`apps/core/core/src/ffi.rs`): rc 0 produced a
/// frame, rc 1 means more input is needed, rc 2 is a recoverable stream error
/// after which the caller must wait for an IDR, and any other value is a hard
/// decoder error. The pipeline needs the distinction to ask the host for a
/// fresh keyframe instead of silently discarding delta frames forever.
enum DecodeStatus { frame, noFrame, needKey, error }

/// Resolves the core cdylib without any build-machine absolute path.
///
/// Search order: explicit `NYADESK_CORE_DLL` override (used by tests and the
/// release layout when set), then beside the running executable and in the
/// platform's app-bundle library directory. When nothing exists the bare
/// soname is returned so the OS loader reports the usual missing-library error.
String resolveCoreLibraryPath({
  Map<String, String>? environment,
  String? executable,
  bool? windows,
}) {
  final env = environment ?? Platform.environment;
  final override = env['NYADESK_CORE_DLL'];
  if (override != null && override.isNotEmpty && File(override).existsSync()) {
    return override;
  }
  final isWindows = windows ?? Platform.isWindows;
  final separator = isWindows ? r'\' : '/';
  final exe = File(executable ?? Platform.resolvedExecutable);
  final dir = exe.parent.path;
  final candidates = <String>[
    if (isWindows)
      '$dir${separator}nyadesk_core.dll'
    else ...[
      '$dir${separator}libnyadesk_core.so',
      '$dir${separator}libnyadesk_core.dylib',
      // macOS bundle: Contents/MacOS/<exe>, libraries in Contents/Frameworks.
      '$dir$separator..${separator}Frameworks${separator}libnyadesk_core.dylib',
    ],
  ];
  for (final path in candidates) {
    if (File(path).existsSync()) return path;
  }
  return isWindows ? 'nyadesk_core.dll' : 'libnyadesk_core.so';
}

/// Minimal binding for `nyadesk_core.dll` (Rust cdylib).
///
/// Only the decoder surface is bound: the Flutter shell feeds Annex-B access
/// units from the daemon and receives RGBA frames that Flutter can upload to a
/// GPU texture without a second conversion.
final class NyadeskCore {
  NyadeskCore._(DynamicLibrary lib)
    : _create = lib.lookupFunction<_CreateNative, _CreateDart>(
        'nyadesk_decoder_create',
      ),
      _destroy = lib.lookupFunction<_HandleNative, _HandleDart>(
        'nyadesk_decoder_destroy',
      ),
      _decode = lib.lookupFunction<_DecodeNative, _DecodeDart>(
        'nyadesk_decoder_decode',
      ),
      _flush = lib.lookupFunction<_HandleNative, _HandleDart>(
        'nyadesk_decoder_flush',
      ),
      _frameFree = lib.lookupFunction<_FrameFreeNative, _FrameFreeDart>(
        'nyadesk_decoded_frame_free',
      ),
      _isHardware = lib
          .lookupFunction<_IntFromHandleNative, _IntFromHandleDart>(
            'nyadesk_decoder_is_hardware',
          ),
      _lastError = lib.lookupFunction<_LastErrorNative, _LastErrorDart>(
        'nyadesk_core_last_error',
      );

  static NyadeskCore? _instance;

  final _CreateDart _create;
  final _HandleDart _destroy;
  final _DecodeDart _decode;
  final _HandleDart _flush;
  final _FrameFreeDart _frameFree;
  final _IntFromHandleDart _isHardware;
  final _LastErrorDart _lastError;

  static NyadeskCore get instance => _instance ??= openFrom(_libraryPath());

  /// Loads the core binding from an explicit library path.
  ///
  /// Used by the cdylib tests, which exercise the repository's build output
  /// directly, and by embedders that ship the library at a custom location.
  static NyadeskCore openFrom(String libraryPath) =>
      NyadeskCore._(DynamicLibrary.open(libraryPath));

  static String _libraryPath() {
    return resolveCoreLibraryPath();
  }

  String? get lastErrorText {
    final raw = _lastError();
    if (raw == nullptr) return null;
    final text = raw.toDartString();
    return text.isEmpty ? null : text;
  }

  VideoDecoder createDecoder() {
    final handle = _create();
    if (handle == nullptr) {
      throw StateError(lastErrorText ?? 'Failed to create video decoder');
    }
    try {
      return VideoDecoder._(this, handle);
    } catch (_) {
      _destroy(handle);
      rethrow;
    }
  }
}

/// One decoded RGBA frame copied out of Rust-owned memory.
final class DecodedVideoFrame {
  const DecodedVideoFrame({
    required this.rgba,
    required this.width,
    required this.height,
    required this.ptsUs,
  });

  final Uint8List rgba;
  final int width;
  final int height;
  final int ptsUs;
}

class VideoDecoder {
  VideoDecoder._(this._core, this._handle);

  final NyadeskCore _core;
  final Pointer<Void> _handle;
  final Pointer<NyadeskDecodedFrame> _out = calloc<NyadeskDecodedFrame>();
  bool _disposed = false;
  int frames = 0;

  /// Result of the last [decode] call; see [DecodeStatus].
  DecodeStatus lastStatus = DecodeStatus.noFrame;

  bool get isHardware => _core._isHardware(_handle) != 0;

  /// Feeds one Annex-B packet. Returns a frame when the decoder produced one,
  /// null otherwise. [lastStatus] then distinguishes "needs more input" (rc 1)
  /// from "needs a keyframe" (rc 2, recoverable) and hard errors.
  DecodedVideoFrame? decode(Uint8List nal) {
    if (_disposed || nal.isEmpty) {
      lastStatus = DecodeStatus.noFrame;
      return null;
    }
    final buffer = malloc<Uint8>(nal.length);
    try {
      buffer.asTypedList(nal.length).setRange(0, nal.length, nal);
      final rc = _core._decode(_handle, buffer, nal.length, 0, 0, _out);
      if (rc != 0) {
        // 2 = Recoverable: missing reference / mid-stream corruption. Keep
        // the decoder alive and let the caller request an IDR.
        if (rc == 2) {
          lastStatus = DecodeStatus.needKey;
        } else {
          lastStatus = DecodeStatus.error;
          _logError('decode rc=$rc');
        }
        return null;
      }
      try {
        final frame = _out.ref;
        if (frame.data == nullptr || frame.width == 0 || frame.height == 0) {
          lastStatus = DecodeStatus.noFrame;
          return null;
        }
        final width = frame.width;
        final height = frame.height;
        final stride = frame.stride == 0 ? width * 4 : frame.stride;
        final rgba = Uint8List(width * height * 4);
        final source = frame.data.asTypedList(stride * height);
        if (stride == width * 4) {
          rgba.setRange(0, rgba.length, source);
        } else {
          for (var y = 0; y < height; y++) {
            rgba.setRange(
              y * width * 4,
              (y + 1) * width * 4,
              source,
              y * stride,
            );
          }
        }
        final pts = frame.ptsUs;
        frames++;
        lastStatus = DecodeStatus.frame;
        return DecodedVideoFrame(
          rgba: rgba,
          width: width,
          height: height,
          ptsUs: pts,
        );
      } finally {
        _core._frameFree(_out);
      }
    } finally {
      malloc.free(buffer);
    }
  }

  void _logError(String message) {
    final detail = _core.lastErrorText;
    stderr.writeln(
      '[nyadesk-core] $message${detail == null ? '' : ': $detail'}',
    );
  }

  void flush() {
    if (!_disposed) _core._flush(_handle);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _core._destroy(_handle);
    calloc.free(_out);
  }
}

final class NyadeskDecodedFrame extends Struct {
  external Pointer<Uint8> data;
  @Uint32()
  external int width;
  @Uint32()
  external int height;
  @Uint32()
  external int stride;
  @Int64()
  external int ptsUs;
}

typedef _CreateNative = Pointer<Void> Function();
typedef _CreateDart = Pointer<Void> Function();

typedef _HandleNative = Void Function(Pointer<Void>);
typedef _HandleDart = void Function(Pointer<Void>);

typedef _DecodeNative =
    Int32 Function(
      Pointer<Void>,
      Pointer<Uint8>,
      IntPtr,
      Uint32,
      Uint32,
      Pointer<NyadeskDecodedFrame>,
    );
typedef _DecodeDart =
    int Function(
      Pointer<Void>,
      Pointer<Uint8>,
      int,
      int,
      int,
      Pointer<NyadeskDecodedFrame>,
    );

typedef _FrameFreeNative = Void Function(Pointer<NyadeskDecodedFrame>);
typedef _FrameFreeDart = void Function(Pointer<NyadeskDecodedFrame>);

typedef _IntFromHandleNative = Int32 Function(Pointer<Void>);
typedef _IntFromHandleDart = int Function(Pointer<Void>);

typedef _LastErrorNative = Pointer<Utf8> Function();
typedef _LastErrorDart = Pointer<Utf8> Function();
