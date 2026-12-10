package com.nyadesk.android.host

import com.nyadesk.android.core.VideoFrame
import com.nyadesk.android.core.VideoFrameHeader
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Resolution and 16px-aligned scaling utilities for Android hardware MediaCodec screen capture.
 */
object ResolutionScaler {
    const val MAX_NATIVE_LONG_EDGE = 3840
    const val MAX_NATIVE_SHORT_EDGE = 2160
    const val ALIGNMENT = 16
    const val MIN_DIMENSION = 16

    /**
     * Returns `(maxWidth, maxHeight)` bounding box for a protocol resolution preset.
     *
     * When [isPortrait] is true, the preset's long and short edges are swapped so a portrait
     * phone screen (e.g. 1080x2400) scales to `720p` (`576x1280`) rather than shrinking to `324x720`.
     */
    fun presetBounds(preset: String?, isPortrait: Boolean = false): Pair<Int, Int> {
        val (longEdge, shortEdge) = when (preset?.lowercase()?.trim()) {
            "native" -> MAX_NATIVE_LONG_EDGE to MAX_NATIVE_SHORT_EDGE
            "1080p" -> 1920 to 1080
            "720p" -> 1280 to 720
            "540p" -> 960 to 540
            else -> 1920 to 1200 // "auto"
        }
        return if (isPortrait) shortEdge to longEdge else longEdge to shortEdge
    }

    /**
     * Computes 16px-aligned `(width, height)` fitting `(srcWidth, srcHeight)` inside
     * `(maxWidth, maxHeight)` without upscaling and while preserving aspect ratio.
     */
    fun computeEncoderSize(
        srcWidth: Int,
        srcHeight: Int,
        maxWidth: Int,
        maxHeight: Int,
    ): Pair<Int, Int> {
        require(srcWidth >= MIN_DIMENSION && srcHeight >= MIN_DIMENSION) {
            "Source dimensions must be >= $MIN_DIMENSION: ${srcWidth}x${srcHeight}"
        }
        require(maxWidth >= MIN_DIMENSION && maxHeight >= MIN_DIMENSION) {
            "Max dimensions must be >= $MIN_DIMENSION: ${maxWidth}x${maxHeight}"
        }

        val cappedMaxW = align16Floor(maxWidth)
        val cappedMaxH = align16Floor(maxHeight)

        if (srcWidth <= maxWidth && srcHeight <= maxHeight) {
            return align16Floor(srcWidth).coerceAtMost(cappedMaxW) to
                align16Floor(srcHeight).coerceAtMost(cappedMaxH)
        }

        val scaleW = maxWidth.toDouble() / srcWidth.toDouble()
        val scaleH = maxHeight.toDouble() / srcHeight.toDouble()
        val scale = min(scaleW, scaleH).coerceAtMost(1.0)

        val scaledW = align16Floor((srcWidth * scale).roundToInt()).coerceAtMost(cappedMaxW)
        val scaledH = align16Floor((srcHeight * scale).roundToInt()).coerceAtMost(cappedMaxH)
        return max(MIN_DIMENSION, scaledW) to max(MIN_DIMENSION, scaledH)
    }

    /**
     * Convenience helper combining [presetBounds] (orientation-aware) and [computeEncoderSize].
     */
    fun computeForPreset(
        srcWidth: Int,
        srcHeight: Int,
        preset: String?,
    ): Pair<Int, Int> {
        val isPortrait = srcHeight > srcWidth
        val (maxW, maxH) = presetBounds(preset, isPortrait)
        return computeEncoderSize(srcWidth, srcHeight, maxW, maxH)
    }

    fun align16Floor(value: Int): Int = max(MIN_DIMENSION, value and (ALIGNMENT - 1).inv())
}

/**
 * Encapsulates Annex-B codec config (SPS/PPS/VPS) caching, keyframe prepending,
 * screen-change detection, and NyaDesk v0.2 30-byte little-endian video packetization.
 */
class VideoPacketizer(
    private val sessionId: ULong,
    codecId: Int = VideoFrame.CODEC_H264,
    private val bt709: Boolean = true,
    private val fullRange: Boolean = false,
) {
    var codecId: Int = codecId
        private set

    private var cachedConfig: ByteArray? = null
    private var seq: ULong = 0UL
    private var lastWidth: Int = -1
    private var lastHeight: Int = -1
    private var lastScreen: Int = -1

    val currentSeq: ULong
        @Synchronized get() = seq

    val hasCachedConfig: Boolean
        @Synchronized get() = cachedConfig != null

    /**
     * Stores SPS/PPS (H.264) or VPS/SPS/PPS (HEVC) parameter sets in Annex-B format.
     */
    @Synchronized
    fun updateCodecConfig(configBytes: ByteArray) {
        if (configBytes.isEmpty()) return
        cachedConfig = ensureAnnexBPrefix(configBytes)
    }

    /**
     * Resets cached config and screen signature (e.g., after encoder reconfiguration or codec switch).
     * Monotonic [seq] is intentionally preserved across reconfigs within the same session.
     */
    @Synchronized
    fun onEncoderReconfigured(newCodecId: Int = codecId) {
        codecId = newCodecId
        cachedConfig = null
        lastWidth = -1
        lastHeight = -1
        lastScreen = -1
    }

    /**
     * Packetizes a single MediaCodec output buffer into a NyaDesk 30-byte header + Annex-B payload.
     *
     * - If [isCodecConfig] is true, caches the config bytes and returns `null` so the config is
     *   prepended onto the next keyframe (`FLAG_KEYFRAME | FLAG_CONFIG`) as one self-contained AU.
     * - Returns `null` if the payload is empty or exceeds [VideoFrame.MAX_FRAME_BYTES].
     */
    @Synchronized
    fun packetize(
        nalBytes: ByteArray,
        width: Int,
        height: Int,
        screen: Int = 0,
        ptsUs: ULong,
        isKeyframe: Boolean,
        isCodecConfig: Boolean = false,
    ): ByteArray? {
        if (nalBytes.isEmpty()) return null

        if (isCodecConfig) {
            updateCodecConfig(nalBytes)
            return null
        }

        val normalizedNal = ensureAnnexBPrefix(nalBytes)
        val hasInlineConfig = startsWithParameterSet(normalizedNal, codecId)
        val configToPrepend = if (isKeyframe && !hasInlineConfig) cachedConfig else null

        val payloadLen = (configToPrepend?.size ?: 0) + normalizedNal.size
        val totalLen = VideoFrame.HEADER_SIZE + payloadLen
        if (totalLen > VideoFrame.MAX_FRAME_BYTES) {
            return null
        }

        val hasConfigFlag = hasInlineConfig || configToPrepend != null
        val screenChanged = lastWidth != width || lastHeight != height || lastScreen != screen

        val flags = VideoFrame.buildFlags(
            keyframe = isKeyframe,
            config = hasConfigFlag,
            screenChanged = screenChanged,
            codecId = codecId,
            bt709 = bt709,
            fullRange = fullRange,
        )

        val frameSeq = seq
        seq += 1UL
        lastWidth = width
        lastHeight = height
        lastScreen = screen

        val packet = ByteArray(totalLen)
        val header = VideoFrameHeader(
            sessionId = sessionId,
            seq = frameSeq,
            flags = flags,
            screen = screen,
            width = width,
            height = height,
            ptsUs = ptsUs,
        )
        header.writeTo(packet, 0)

        var offset = VideoFrame.HEADER_SIZE
        if (configToPrepend != null) {
            System.arraycopy(configToPrepend, 0, packet, offset, configToPrepend.size)
            offset += configToPrepend.size
        }
        System.arraycopy(normalizedNal, 0, packet, offset, normalizedNal.size)
        return packet
    }

    companion object {
        private val ANNEX_B_START_CODE = byteArrayOf(0x00, 0x00, 0x00, 0x01)

        /**
         * Ensures the byte array begins with an Annex-B start code (`00 00 01` or `00 00 00 01`).
         */
        fun ensureAnnexBPrefix(bytes: ByteArray): ByteArray {
            if (hasAnnexBStartCode(bytes)) return bytes.copyOf()
            val out = ByteArray(ANNEX_B_START_CODE.size + bytes.size)
            System.arraycopy(ANNEX_B_START_CODE, 0, out, 0, ANNEX_B_START_CODE.size)
            System.arraycopy(bytes, 0, out, ANNEX_B_START_CODE.size, bytes.size)
            return out
        }

        fun hasAnnexBStartCode(bytes: ByteArray, offset: Int = 0): Boolean {
            if (bytes.size - offset >= 4 &&
                bytes[offset] == 0.toByte() &&
                bytes[offset + 1] == 0.toByte() &&
                bytes[offset + 2] == 0.toByte() &&
                bytes[offset + 3] == 1.toByte()
            ) {
                return true
            }
            if (bytes.size - offset >= 3 &&
                bytes[offset] == 0.toByte() &&
                bytes[offset + 1] == 0.toByte() &&
                bytes[offset + 2] == 1.toByte()
            ) {
                return true
            }
            return false
        }

        /**
         * Inspects the leading Annex-B NAL unit to detect whether parameter sets
         * (H.264 SPS=7 / PPS=8, HEVC VPS=32 / SPS=33 / PPS=34) are already inline.
         */
        fun startsWithParameterSet(annexB: ByteArray, codecId: Int): Boolean {
            val headerIdx = when {
                annexB.size >= 5 &&
                    annexB[0] == 0.toByte() &&
                    annexB[1] == 0.toByte() &&
                    annexB[2] == 0.toByte() &&
                    annexB[3] == 1.toByte() -> 4
                annexB.size >= 4 &&
                    annexB[0] == 0.toByte() &&
                    annexB[1] == 0.toByte() &&
                    annexB[2] == 1.toByte() -> 3
                else -> return false
            }
            val firstNalByte = annexB[headerIdx].toInt() and 0xFF
            return when (codecId) {
                VideoFrame.CODEC_HEVC -> {
                    val nalType = (firstNalByte ushr 1) and 0x3F
                    nalType == 32 || nalType == 33 || nalType == 34
                }
                else -> {
                    val nalType = firstNalByte and 0x1F
                    nalType == 7 || nalType == 8
                }
            }
        }
    }
}
