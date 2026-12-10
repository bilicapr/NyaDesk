package com.nyadesk.android.controller

import com.nyadesk.android.core.VideoFrame
import java.io.ByteArrayOutputStream

/**
 * Pure-Kotlin Annex-B NAL unit inspector for H.264 (AVC) and H.265 (HEVC).
 *
 * Used by [VideoFrameGate] and [VideoDecoder] to extract/cache SPS/PPS/VPS codec-specific
 * configuration data (CSD) and identify IDR access units even when flags are incomplete.
 */
object AnnexBParser {

    data class NalSlice(
        val startCodeOffset: Int,
        val nalOffset: Int,
        val endOffset: Int,
        val nalType: Int,
    ) {
        val totalLength: Int get() = endOffset - startCodeOffset
        val payloadLength: Int get() = endOffset - nalOffset
    }

    data class ExtractedCsd(
        val csd0: ByteArray?,
        val csd1: ByteArray?,
        val combinedAnnexB: ByteArray,
    ) {
        override fun equals(other: Any?): Boolean {
            if (this === other) return true
            if (other !is ExtractedCsd) return false
            return csd0.contentEqualsNullable(other.csd0) &&
                csd1.contentEqualsNullable(other.csd1) &&
                combinedAnnexB.contentEquals(other.combinedAnnexB)
        }

        override fun hashCode(): Int {
            var r = csd0?.contentHashCode() ?: 0
            r = 31 * r + (csd1?.contentHashCode() ?: 0)
            r = 31 * r + combinedAnnexB.contentHashCode()
            return r
        }
    }

    // H.264 NAL unit types (5-bit: header & 0x1F)
    const val H264_NAL_IDR = 5
    const val H264_NAL_SPS = 7
    const val H264_NAL_PPS = 8

    // HEVC NAL unit types (6-bit: (header ushr 1) & 0x3F)
    const val HEVC_NAL_IDR_W_RADL = 19
    const val HEVC_NAL_IDR_N_LP = 20
    const val HEVC_NAL_CRA_NUT = 21
    const val HEVC_NAL_VPS = 32
    const val HEVC_NAL_SPS = 33
    const val HEVC_NAL_PPS = 34

    fun normalizeCodecId(rawCodecId: Int): Int = when (rawCodecId) {
        VideoFrame.CODEC_HEVC -> VideoFrame.CODEC_HEVC
        VideoFrame.CODEC_AV1 -> VideoFrame.CODEC_AV1
        else -> VideoFrame.CODEC_H264 // CODEC_LEGACY (0) and CODEC_H264 (1) map to H.264
    }

    fun codecDisplayName(codecId: Int): String = when (normalizeCodecId(codecId)) {
        VideoFrame.CODEC_HEVC -> "H.265"
        VideoFrame.CODEC_AV1 -> "AV1"
        else -> "H.264"
    }

    fun codecMimeType(codecId: Int): String = when (normalizeCodecId(codecId)) {
        VideoFrame.CODEC_HEVC -> "video/hevc"
        VideoFrame.CODEC_AV1 -> "video/av01"
        else -> "video/avc"
    }

    /**
     * Parses Annex-B start-code delimited NAL units (`00 00 01` or `00 00 00 01`).
     */
    fun parseNalUnits(data: ByteArray, codecId: Int): List<NalSlice> {
        val normCodec = normalizeCodecId(codecId)
        if (normCodec == VideoFrame.CODEC_AV1 || data.size < 4) return emptyList()

        val starts = ArrayList<Pair<Int, Int>>(6) // (startCodeOffset, nalOffset)
        var i = 0
        val limit = data.size - 3
        while (i <= limit) {
            if (data[i].toInt() == 0 && data[i + 1].toInt() == 0) {
                if (data[i + 2].toInt() == 1) {
                    starts.add(i to (i + 3))
                    i += 3
                    continue
                } else if (i + 3 < data.size && data[i + 2].toInt() == 0 && data[i + 3].toInt() == 1) {
                    starts.add(i to (i + 4))
                    i += 4
                    continue
                }
            }
            i++
        }

        if (starts.isEmpty()) return emptyList()

        val result = ArrayList<NalSlice>(starts.size)
        for (idx in starts.indices) {
            val (scOff, nalOff) = starts[idx]
            val endOff = if (idx + 1 < starts.size) starts[idx + 1].first else data.size
            if (nalOff >= endOff) continue
            val headerByte = data[nalOff].toInt() and 0xFF
            val nalType = when (normCodec) {
                VideoFrame.CODEC_HEVC -> (headerByte ushr 1) and 0x3F
                else -> headerByte and 0x1F
            }
            result.add(NalSlice(scOff, nalOff, endOff, nalType))
        }
        return result
    }

    fun isParameterSetNal(nalType: Int, codecId: Int): Boolean = when (normalizeCodecId(codecId)) {
        VideoFrame.CODEC_HEVC -> nalType == HEVC_NAL_VPS || nalType == HEVC_NAL_SPS || nalType == HEVC_NAL_PPS
        VideoFrame.CODEC_H264 -> nalType == H264_NAL_SPS || nalType == H264_NAL_PPS
        else -> false
    }

    fun isIdrNal(nalType: Int, codecId: Int): Boolean = when (normalizeCodecId(codecId)) {
        VideoFrame.CODEC_HEVC -> nalType == HEVC_NAL_IDR_W_RADL || nalType == HEVC_NAL_IDR_N_LP || nalType == HEVC_NAL_CRA_NUT
        VideoFrame.CODEC_H264 -> nalType == H264_NAL_IDR
        else -> false
    }

    fun containsIdr(data: ByteArray, codecId: Int): Boolean =
        parseNalUnits(data, codecId).any { isIdrNal(it.nalType, codecId) }

    fun containsParameterSets(data: ByteArray, codecId: Int): Boolean =
        parseNalUnits(data, codecId).any { isParameterSetNal(it.nalType, codecId) }

    fun containsOnlyParameterSets(data: ByteArray, codecId: Int): Boolean {
        val units = parseNalUnits(data, codecId)
        return units.isNotEmpty() && units.all { isParameterSetNal(it.nalType, codecId) }
    }

    /**
     * Extracts cached codec configuration (SPS/PPS for H.264, VPS/SPS/PPS for HEVC).
     * Returns null if no parameter sets are present in [data].
     */
    fun extractCsd(data: ByteArray, codecId: Int): ExtractedCsd? {
        val normCodec = normalizeCodecId(codecId)
        val units = parseNalUnits(data, normCodec)
        if (units.isEmpty()) return null

        return when (normCodec) {
            VideoFrame.CODEC_H264 -> {
                val sps = units.firstOrNull { it.nalType == H264_NAL_SPS }
                val pps = units.firstOrNull { it.nalType == H264_NAL_PPS }
                if (sps == null && pps == null) return null
                val spsBytes = sps?.let { data.copyOfRange(it.startCodeOffset, it.endOffset) }
                val ppsBytes = pps?.let { data.copyOfRange(it.startCodeOffset, it.endOffset) }
                val combined = ByteArrayOutputStream().apply {
                    if (spsBytes != null) write(spsBytes)
                    if (ppsBytes != null) write(ppsBytes)
                }.toByteArray()
                ExtractedCsd(csd0 = spsBytes, csd1 = ppsBytes, combinedAnnexB = combined)
            }
            VideoFrame.CODEC_HEVC -> {
                val vps = units.firstOrNull { it.nalType == HEVC_NAL_VPS }
                val sps = units.firstOrNull { it.nalType == HEVC_NAL_SPS }
                val pps = units.firstOrNull { it.nalType == HEVC_NAL_PPS }
                if (vps == null && sps == null && pps == null) return null
                val combined = ByteArrayOutputStream().apply {
                    if (vps != null) write(data, vps.startCodeOffset, vps.totalLength)
                    if (sps != null) write(data, sps.startCodeOffset, sps.totalLength)
                    if (pps != null) write(data, pps.startCodeOffset, pps.totalLength)
                }.toByteArray()
                ExtractedCsd(csd0 = combined, csd1 = null, combinedAnnexB = combined)
            }
            else -> null
        }
    }

    /**
     * Prepends [csd] before [accessUnit] if [accessUnit] does not already contain parameter sets.
     */
    fun prependCsdIfMissing(accessUnit: ByteArray, csd: ExtractedCsd?, codecId: Int): ByteArray {
        if (csd == null || csd.combinedAnnexB.isEmpty()) return accessUnit
        if (containsParameterSets(accessUnit, codecId)) return accessUnit
        val out = ByteArray(csd.combinedAnnexB.size + accessUnit.size)
        System.arraycopy(csd.combinedAnnexB, 0, out, 0, csd.combinedAnnexB.size)
        System.arraycopy(accessUnit, 0, out, csd.combinedAnnexB.size, accessUnit.size)
        return out
    }

    private fun ByteArray?.contentEqualsNullable(other: ByteArray?): Boolean = when {
        this === other -> true
        this == null || other == null -> false
        else -> this.contentEquals(other)
    }
}

/**
 * Pure-Kotlin state machine governing frame acceptance, IDR gating, sequence-gap recovery,
 * CSD caching, dynamic stream reconfiguration, and latency-bounded queue dropping.
 *
 * All time arguments are monotonic milliseconds ([nowMs]) so unit tests are deterministic.
 */
class VideoFrameGate(
    private val idrCooldownMs: Long = DEFAULT_IDR_COOLDOWN_MS,
    private val maxPendingFrames: Int = DEFAULT_MAX_PENDING_FRAMES,
    private val maxQueueLatencyMs: Long = DEFAULT_MAX_QUEUE_LATENCY_MS,
) {
    data class StreamConfig(
        val codecId: Int,
        val width: Int,
        val height: Int,
        val bt709: Boolean,
        val fullRange: Boolean,
    )

    sealed interface Decision {
        data class Drop(
            val reason: DropReason,
            val requestForceIdr: Boolean,
        ) : Decision

        data class ConfigOnly(
            val csd: AnnexBParser.ExtractedCsd,
            val requestForceIdr: Boolean,
        ) : Decision

        data class Decode(
            val frame: VideoFrame,
            val payload: ByteArray,
            val isKeyframe: Boolean,
            val config: StreamConfig,
            val csd: AnnexBParser.ExtractedCsd?,
            val needsReconfigure: Boolean,
            val clearQueueFirst: Boolean,
            val requestForceIdr: Boolean,
        ) : Decision
    }

    enum class DropReason {
        EMPTY_NAL,
        SESSION_MISMATCH,
        AWAITING_IDR,
        QUEUE_OVERFLOW,
    }

    var expectedSessionId: ULong? = null
        private set

    var awaitingIdr: Boolean = true
        private set

    var activeConfig: StreamConfig? = null
        private set

    var cachedCsd: AnnexBParser.ExtractedCsd? = null
        private set

    private var cachedCsdCodecId: Int? = null

    var lastSeq: ULong? = null
        private set

    var lostFrameCount: Long = 0L
        private set

    var droppedAwaitingIdrCount: Long = 0L
        private set

    var droppedOverflowCount: Long = 0L
        private set

    private var lastIdrRequestMs: Long = Long.MIN_VALUE

    fun setExpectedSessionId(sessionId: ULong?) {
        if (expectedSessionId != sessionId) {
            expectedSessionId = sessionId
            resetStreamState()
        }
    }

    fun resetStreamState() {
        awaitingIdr = true
        activeConfig = null
        cachedCsd = null
        cachedCsdCodecId = null
        lastSeq = null
        lastIdrRequestMs = Long.MIN_VALUE
    }

    /**
     * Marks the decoder as requiring a fresh IDR (e.g., on surface attach or decode error).
     * Returns true if a `force_idr` control message should be sent now (respecting cooldown).
     */
    fun requireIdr(nowMs: Long): Boolean {
        awaitingIdr = true
        return consumeIdrRequestToken(nowMs)
    }

    /**
     * Evaluates an incoming [VideoFrame] given the current queue depth and oldest queued frame age.
     */
    fun evaluate(
        frame: VideoFrame,
        nowMs: Long,
        currentQueueSize: Int = 0,
        oldestQueuedAgeMs: Long = 0L,
    ): Decision {
        if (frame.nal.isEmpty()) {
            return Decision.Drop(DropReason.EMPTY_NAL, requestForceIdr = false)
        }

        val expected = expectedSessionId
        if (expected != null && frame.sessionId != 0uL && frame.sessionId != expected) {
            return Decision.Drop(DropReason.SESSION_MISMATCH, requestForceIdr = false)
        }

        val normCodec = AnnexBParser.normalizeCodecId(frame.codecId)

        // If codec changed, old cached CSD belongs to the previous codec and must be cleared.
        if ((activeConfig != null && activeConfig!!.codecId != normCodec) ||
            (cachedCsdCodecId != null && cachedCsdCodecId != normCodec)
        ) {
            cachedCsd = null
            cachedCsdCodecId = null
        }

        // Update cached CSD whenever FLAG_CONFIG is set or parameter sets appear in the NAL stream.
        val extracted = AnnexBParser.extractCsd(frame.nal, normCodec)
        if (extracted != null) {
            cachedCsd = mergeCsd(cachedCsd, extracted, normCodec)
            cachedCsdCodecId = normCodec
        } else if (frame.isConfig) {
            // Fallback for opaque config buffers (e.g., AV1) where Annex-B parser doesn't apply.
            cachedCsd = AnnexBParser.ExtractedCsd(
                csd0 = frame.nal.copyOf(),
                csd1 = null,
                combinedAnnexB = frame.nal.copyOf(),
            )
            cachedCsdCodecId = normCodec
        }

        // Handle config-only packets (e.g. SPS/PPS sent separately before IDR).
        val isConfigOnly = (frame.isConfig && !frame.isKeyframe && !AnnexBParser.containsIdr(frame.nal, normCodec)) ||
            AnnexBParser.containsOnlyParameterSets(frame.nal, normCodec)
        if (isConfigOnly) {
            val csd = cachedCsd
            if (csd != null) {
                return Decision.ConfigOnly(
                    csd = csd,
                    requestForceIdr = if (awaitingIdr) consumeIdrRequestToken(nowMs) else false,
                )
            }
        }

        val isKeyframe = frame.isKeyframe || AnnexBParser.containsIdr(frame.nal, normCodec)

        // Sequence gap tracking (matching desktop RemoteView::enqueueVideoPacket).
        var idrNeeded = false
        val prevSeq = lastSeq
        if (prevSeq != null && frame.seq > prevSeq + 1uL && (frame.seq - prevSeq) < 1000uL) {
            lostFrameCount += (frame.seq - prevSeq - 1uL).toLong()
            if (!isKeyframe) {
                awaitingIdr = true
                idrNeeded = true
            }
        }
        lastSeq = frame.seq

        // Drop non-keyframes while waiting for an IDR to establish a valid reference chain.
        if (awaitingIdr && !isKeyframe) {
            droppedAwaitingIdrCount++
            return Decision.Drop(
                reason = DropReason.AWAITING_IDR,
                requestForceIdr = consumeIdrRequestToken(nowMs),
            )
        }

        // Check queue overflow / latency budget for non-keyframes.
        if (!isKeyframe && (currentQueueSize >= maxPendingFrames ||
                (currentQueueSize > 0 && oldestQueuedAgeMs > maxQueueLatencyMs))
        ) {
            droppedOverflowCount += currentQueueSize + 1L
            awaitingIdr = true
            return Decision.Drop(
                reason = DropReason.QUEUE_OVERFLOW,
                requestForceIdr = consumeIdrRequestToken(nowMs),
            )
        }

        val newConfig = StreamConfig(
            codecId = normCodec,
            width = if (frame.width > 0) frame.width else (activeConfig?.width ?: DEFAULT_WIDTH),
            height = if (frame.height > 0) frame.height else (activeConfig?.height ?: DEFAULT_HEIGHT),
            bt709 = frame.isBt709,
            fullRange = frame.isFullRange,
        )

        val prevConfig = activeConfig
        val needsReconfigure = prevConfig == null ||
            prevConfig != newConfig ||
            frame.isScreenChanged

        if (needsReconfigure && !isKeyframe) {
            // Stream parameters changed mid-GOP without a keyframe: wait for an IDR.
            awaitingIdr = true
            droppedAwaitingIdrCount++
            return Decision.Drop(
                reason = DropReason.AWAITING_IDR,
                requestForceIdr = consumeIdrRequestToken(nowMs),
            )
        }

        if (isKeyframe) {
            awaitingIdr = false
        }
        activeConfig = newConfig

        // On keyframes (especially after reconfigure), ensure SPS/PPS/VPS precede the IDR slice.
        val payload = if (isKeyframe) {
            AnnexBParser.prependCsdIfMissing(frame.nal, cachedCsd, normCodec)
        } else {
            frame.nal
        }

        // Fresh IDR supersedes any queued older frames immediately for lowest latency.
        val clearQueueFirst = isKeyframe && currentQueueSize > 0

        return Decision.Decode(
            frame = frame,
            payload = payload,
            isKeyframe = isKeyframe,
            config = newConfig,
            csd = cachedCsd,
            needsReconfigure = needsReconfigure,
            clearQueueFirst = clearQueueFirst,
            requestForceIdr = if (idrNeeded) consumeIdrRequestToken(nowMs) else false,
        )
    }

    fun consumeIdrRequestToken(nowMs: Long): Boolean {
        if (lastIdrRequestMs == Long.MIN_VALUE || (nowMs - lastIdrRequestMs) >= idrCooldownMs) {
            lastIdrRequestMs = nowMs
            return true
        }
        return false
    }

    private fun mergeCsd(
        previous: AnnexBParser.ExtractedCsd?,
        current: AnnexBParser.ExtractedCsd,
        codecId: Int,
    ): AnnexBParser.ExtractedCsd {
        if (codecId != VideoFrame.CODEC_H264 || previous == null) {
            return current
        }
        val sps = current.csd0 ?: previous.csd0
        val pps = current.csd1 ?: previous.csd1
        val combined = ByteArrayOutputStream().apply {
            if (sps != null) write(sps)
            if (pps != null) write(pps)
        }.toByteArray()
        return AnnexBParser.ExtractedCsd(csd0 = sps, csd1 = pps, combinedAnnexB = combined)
    }

    companion object {
        const val DEFAULT_IDR_COOLDOWN_MS = 400L
        const val DEFAULT_MAX_PENDING_FRAMES = 32
        const val DEFAULT_MAX_QUEUE_LATENCY_MS = 100L
        const val DEFAULT_WIDTH = 1920
        const val DEFAULT_HEIGHT = 1080
    }
}
