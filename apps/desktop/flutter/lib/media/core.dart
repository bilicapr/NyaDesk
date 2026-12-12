import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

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

  static NyadeskCore get instance =>
      _instance ??= NyadeskCore._(DynamicLibrary.open(_libraryPath()));

  static String _libraryPath() {
    final override = Platform.environment['NYADESK_CORE_DLL'];
    if (override != null &&
        override.isNotEmpty &&
        File(override).existsSync()) {
      return override;
    }
    final candidates = <String>[
      '${File(Platform.resolvedExecutable).parent.path}\\nyadesk_core.dll',
      r'E:\Users\Administrator\Desktop\code\NyaDesk\apps\core\target\release\nyadesk_core.dll',
    ];
    for (final path in candidates) {
      if (File(path).existsSync()) return path;
    }
    return 'nyadesk_core.dll';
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

  bool get isHardware => _core._isHardware(_handle) != 0;

  /// Feeds one Annex-B packet. Returns a frame when the decoder produced one,
  /// null when it needs more data (rc 1) or hit a recoverable stream error.
  DecodedVideoFrame? decode(Uint8List nal) {
    if (_disposed || nal.isEmpty) return null;
    final buffer = malloc<Uint8>(nal.length);
    try {
      buffer.asTypedList(nal.length).setRange(0, nal.length, nal);
      final rc = _core._decode(_handle, buffer, nal.length, 0, 0, _out);
      if (rc != 0) {
        if (rc < 0) _logError('decode rc=$rc');
        return null;
      }
      try {
        final frame = _out.ref;
        if (frame.data == nullptr || frame.width == 0 || frame.height == 0) {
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
