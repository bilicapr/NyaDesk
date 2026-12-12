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

/// One media-pipe video frame: a fixed 30-byte header followed by one Annex-B
/// access unit (`proto/protocol.md` §2.3).
///
/// The decoder must never see the header, so [parse] hands out a zero-copy
/// window onto the access unit only.
final class VideoFrame {
  const VideoFrame({
    required this.sessionId,
    required this.seq,
    required this.flags,
    required this.screen,
    required this.width,
    required this.height,
    required this.ptsUs,
    required this.nal,
  });

  /// Bytes of the fixed header that precedes every access unit.
  static const int headerSize = 30;

  static const int _flagKeyframe = 1 << 0;
  static const int _flagConfig = 1 << 1;
  static const int _flagScreenChanged = 1 << 2;
  static const int _flagBt709 = 1 << 5;
  static const int _flagFullRange = 1 << 6;

  final int sessionId;
  final int seq;
  final int flags;
  final int screen;
  final int width;
  final int height;
  final int ptsUs;

  /// The Annex-B bytes, viewed in place.
  final Uint8List nal;

  bool get isKeyframe => flags & _flagKeyframe != 0;
  bool get hasConfig => flags & _flagConfig != 0;
  bool get screenChanged => flags & _flagScreenChanged != 0;

  /// `0` legacy/auto, `1` H.264, `2` HEVC, `3` AV1.
  int get codecId => (flags >> 3) & 0x3;

  /// Colour metadata packed for `nyadesk_decoder_decode_yuv_ex`: bit 0 BT.709,
  /// bit 1 full range. Mirrors `NYADESK_FLAG_COLOR_*` on the Rust side.
  int get colorFlags => (flags & _flagBt709 != 0 ? 1 : 0) | (flags & _flagFullRange != 0 ? 2 : 0);

  /// Returns null when the payload is too short or carries no access unit.
  static VideoFrame? parse(Uint8List payload) {
    if (payload.length <= headerSize) return null;
    final view = ByteData.view(payload.buffer, payload.offsetInBytes, payload.length);
    final nal = Uint8List.sublistView(payload, headerSize);
    if (nal.isEmpty) return null;
    return VideoFrame(
      sessionId: view.getUint64(0, Endian.little),
      seq: view.getUint64(8, Endian.little),
      flags: view.getUint8(16),
      screen: view.getUint8(17),
      width: view.getUint16(18, Endian.little),
      height: view.getUint16(20, Endian.little),
      ptsUs: view.getUint64(22, Endian.little),
      nal: nal,
    );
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
