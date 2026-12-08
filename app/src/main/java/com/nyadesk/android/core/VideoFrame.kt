package com.nyadesk.android.core

import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * 30-byte little-endian video frame header defined in NyaDesk Protocol v0.2 §2.3:
 *
 * ```
 * Offset  Size  Field
 * 0       8     u64 session_id
 * 8       8     u64 seq
 * 16      1     u8  flags
 * 17      1     u8  screen
 * 18      2     u16 width
 * 20      2     u16 height
 * 22      8     u64 pts_us
 * ```
 */
data class VideoFrameHeader(
    val sessionId: ULong,
    val seq: ULong,
    val flags: Int,
    val screen: Int,
    val width: Int,
    val height: Int,
    val ptsUs: ULong,
) {
    val isKeyframe: Boolean
        get() = (flags and VideoFrame.FLAG_KEYFRAME) != 0

    val isConfig: Boolean
        get() = (flags and VideoFrame.FLAG_CONFIG) != 0

    val isScreenChanged: Boolean
        get() = (flags and VideoFrame.FLAG_SCREEN_CHANGED) != 0

    val codecId: Int
        get() = (flags and VideoFrame.CODEC_MASK) ushr VideoFrame.CODEC_SHIFT

    val isBt709: Boolean
        get() = (flags and VideoFrame.FLAG_COLOR_BT709) != 0

    val isFullRange: Boolean
        get() = (flags and VideoFrame.FLAG_COLOR_FULL_RANGE) != 0

    fun writeTo(dst: ByteArray, offset: Int = 0) {
        require(offset >= 0 && dst.size - offset >= VideoFrame.HEADER_SIZE) {
            "Destination buffer too small: need ${VideoFrame.HEADER_SIZE} bytes at offset $offset, size=${dst.size}"
        }
        val buf = ByteBuffer.wrap(dst, offset, VideoFrame.HEADER_SIZE).order(ByteOrder.LITTLE_ENDIAN)
        buf.putLong(sessionId.toLong())
        buf.putLong(seq.toLong())
        buf.put((flags and 0xFF).toByte())
        buf.put((screen and 0xFF).toByte())
        buf.putShort((width and 0xFFFF).toShort())
        buf.putShort((height and 0xFFFF).toShort())
        buf.putLong(ptsUs.toLong())
    }

    fun toBytes(): ByteArray {
        val out = ByteArray(VideoFrame.HEADER_SIZE)
        writeTo(out, 0)
        return out
    }

    companion object {
        fun parse(bytes: ByteArray, offset: Int = 0): VideoFrameHeader {
            require(offset >= 0 && bytes.size - offset >= VideoFrame.HEADER_SIZE) {
                "Video frame header truncated: need ${VideoFrame.HEADER_SIZE} bytes at offset $offset, size=${bytes.size}"
            }
            val buf = ByteBuffer.wrap(bytes, offset, VideoFrame.HEADER_SIZE).order(ByteOrder.LITTLE_ENDIAN)
            val sessionId = buf.long.toULong()
            val seq = buf.long.toULong()
            val flags = buf.get().toInt() and 0xFF
            val screen = buf.get().toInt() and 0xFF
            val width = buf.short.toInt() and 0xFFFF
            val height = buf.short.toInt() and 0xFFFF
            val ptsUs = buf.long.toULong()
            return VideoFrameHeader(
                sessionId = sessionId,
                seq = seq,
                flags = flags,
                screen = screen,
                width = width,
                height = height,
                ptsUs = ptsUs,
            )
        }
    }
}

/**
 * Complete NyaDesk binary video frame (30-byte little-endian header + Annex-B NAL access unit).
 */
data class VideoFrame(
    val sessionId: ULong,
    val seq: ULong,
    val flags: Int,
    val screen: Int,
    val width: Int,
    val height: Int,
    val ptsUs: ULong,
    val nal: ByteArray,
) {
    val header: VideoFrameHeader
        get() = VideoFrameHeader(
            sessionId = sessionId,
            seq = seq,
            flags = flags,
            screen = screen,
            width = width,
            height = height,
            ptsUs = ptsUs,
        )

    val isKeyframe: Boolean
        get() = (flags and FLAG_KEYFRAME) != 0

    val isConfig: Boolean
        get() = (flags and FLAG_CONFIG) != 0

    val isScreenChanged: Boolean
        get() = (flags and FLAG_SCREEN_CHANGED) != 0

    val codecId: Int
        get() = (flags and CODEC_MASK) ushr CODEC_SHIFT

    val isBt709: Boolean
        get() = (flags and FLAG_COLOR_BT709) != 0

    val isFullRange: Boolean
        get() = (flags and FLAG_COLOR_FULL_RANGE) != 0

    val codecMimeType: String
        get() = when (codecId) {
            CODEC_HEVC -> "video/hevc"
            CODEC_AV1 -> "video/av01"
            else -> "video/avc"
        }

    fun toBytes(): ByteArray {
        val out = ByteArray(HEADER_SIZE + nal.size)
        encodeInto(out, 0)
        return out
    }

    fun encodeInto(dst: ByteArray, offset: Int = 0): Int {
        val total = HEADER_SIZE + nal.size
        require(offset >= 0 && dst.size - offset >= total) {
            "Destination buffer too small: need $total bytes at offset $offset, size=${dst.size}"
        }
        header.writeTo(dst, offset)
        if (nal.isNotEmpty()) {
            System.arraycopy(nal, 0, dst, offset + HEADER_SIZE, nal.size)
        }
        return total
    }

    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is VideoFrame) return false
        return sessionId == other.sessionId &&
            seq == other.seq &&
            flags == other.flags &&
            screen == other.screen &&
            width == other.width &&
            height == other.height &&
            ptsUs == other.ptsUs &&
            nal.contentEquals(other.nal)
    }

    override fun hashCode(): Int {
        var result = sessionId.hashCode()
        result = 31 * result + seq.hashCode()
        result = 31 * result + flags
        result = 31 * result + screen
        result = 31 * result + width
        result = 31 * result + height
        result = 31 * result + ptsUs.hashCode()
        result = 31 * result + nal.contentHashCode()
        return result
    }

    companion object {
        const val HEADER_SIZE = 30
        const val MAX_FRAME_BYTES = 16 * 1024 * 1024

        const val FLAG_KEYFRAME = 0x01
        const val FLAG_CONFIG = 0x02
        const val FLAG_SCREEN_CHANGED = 0x04

        const val CODEC_MASK = 0x18
        const val CODEC_SHIFT = 3
        const val CODEC_LEGACY = 0
        const val CODEC_H264 = 1
        const val CODEC_HEVC = 2
        const val CODEC_AV1 = 3

        const val FLAG_COLOR_BT709 = 0x20
        const val FLAG_COLOR_FULL_RANGE = 0x40
        const val FLAG_RESERVED = 0x80

        fun buildFlags(
            keyframe: Boolean = false,
            config: Boolean = false,
            screenChanged: Boolean = false,
            codecId: Int = CODEC_H264,
            bt709: Boolean = false,
            fullRange: Boolean = false,
        ): Int {
            var f = 0
            if (keyframe) f = f or FLAG_KEYFRAME
            if (config) f = f or FLAG_CONFIG
            if (screenChanged) f = f or FLAG_SCREEN_CHANGED
            f = f or ((codecId and 0x03) shl CODEC_SHIFT)
            if (bt709) f = f or FLAG_COLOR_BT709
            if (fullRange) f = f or FLAG_COLOR_FULL_RANGE
            return f and 0x7F
        }

        fun parseHeader(bytes: ByteArray, offset: Int = 0): VideoFrameHeader =
            VideoFrameHeader.parse(bytes, offset)

        fun parse(bytes: ByteArray, offset: Int = 0, length: Int = bytes.size - offset): VideoFrame {
            require(offset >= 0 && length >= HEADER_SIZE && offset + length <= bytes.size) {
                "Invalid video frame slice: offset=$offset, length=$length, size=${bytes.size}"
            }
            require(length <= MAX_FRAME_BYTES) {
                "Video frame exceeds max size ($MAX_FRAME_BYTES): $length"
            }
            val header = VideoFrameHeader.parse(bytes, offset)
            val nalLen = length - HEADER_SIZE
            val nal = if (nalLen > 0) {
                bytes.copyOfRange(offset + HEADER_SIZE, offset + length)
            } else {
                ByteArray(0)
            }
            return VideoFrame(
                sessionId = header.sessionId,
                seq = header.seq,
                flags = header.flags,
                screen = header.screen,
                width = header.width,
                height = header.height,
                ptsUs = header.ptsUs,
                nal = nal,
            )
        }
    }
}
