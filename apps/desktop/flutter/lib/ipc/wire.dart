import 'dart:convert';
import 'dart:typed_data';

/// Local IPC framing shared with `apps/network/internal/ipc` and the Rust host.
///
/// Frame layout: `[u32 little-endian total length][u8 kind][payload]` where
/// `total length` counts the kind byte plus the payload. The kind byte values
/// are fixed by `ipcwire.h`; the media reader relies on them as well.
abstract final class IpcKind {
  static const int control = 1;
  static const int video = 2;
  static const int input = 3;
  static const int clipboard = 4;
  static const int audio = 5;
  static const int file = 6;
}

abstract final class IpcLimits {
  static const int headerSize = 5;
  static const int maxFrame = 16 * 1024 * 1024;
  static const int maxControlPayload = 64 * 1024;
  static const int maxAudioPcm = 24 * 1024;
  static const int maxAudioPayload = 8 + 4 + 16 + maxAudioPcm;
  static const int proto = 1;
}

/// A decoded frame taken straight off the control or media pipe.
final class IpcFrame {
  const IpcFrame(this.kind, this.payload);

  final int kind;
  final Uint8List payload;

  bool get isControl => kind == IpcKind.control;
  bool get isVideo => kind == IpcKind.video;

  Map<String, dynamic>? get asJson {
    if (!isControl || payload.isEmpty) return null;
    try {
      final decoded = jsonDecode(utf8.decode(payload));
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      return null;
    }
  }
}

/// Builds the wire frame for [kind] and returns the bytes to write.
Uint8List encodeFrame(int kind, List<int> payload) {
  final total = payload.length + 1;
  final frame = Uint8List(IpcLimits.headerSize + payload.length);
  final view = ByteData.view(frame.buffer);
  view.setUint32(0, total, Endian.little);
  frame[4] = kind;
  frame.setRange(IpcLimits.headerSize, frame.length, payload);
  return frame;
}
