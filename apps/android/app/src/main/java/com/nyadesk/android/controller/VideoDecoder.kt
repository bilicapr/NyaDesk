package com.nyadesk.android.controller

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.SystemClock
import android.util.Log
import android.view.Surface
import com.nyadesk.android.core.VideoFrame
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.nio.ByteBuffer
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

data class VideoDecoderStats(
    val videoWidth: Int = 0,
    val videoHeight: Int = 0,
    val decodeFps: Float = 0f,
    val codecName: String = "H.264",
    val currentScreen: Int = 0,
    val isHardwareAccelerated: Boolean = false,
    val videoReady: Boolean = false,
)

/**
 * Low-latency hardware [MediaCodec] decoder rendering zero-copy directly to an Android [Surface].
 *
 * Supports H.264 (`video/avc`), HEVC (`video/hevc`), and AV1 (`video/av01`) Annex-B frames
 * wrapped with NyaDesk's 30-byte little-endian [VideoFrame] header.
 */
class VideoDecoder(
    private val onForceIdrNeeded: () -> Unit = {},
) {
    private data class QueuedDecodeItem(
        val payload: ByteArray,
        val ptsUs: Long,
        val isKeyframe: Boolean,
        val screen: Int,
        val config: VideoFrameGate.StreamConfig,
        val csd: AnnexBParser.ExtractedCsd?,
        val needsReconfigure: Boolean,
        val enqueuedAtMs: Long,
        val streamGeneration: Long,
    )

    private val _stats = MutableStateFlow(VideoDecoderStats())
    val stats: StateFlow<VideoDecoderStats> = _stats.asStateFlow()

    private val queueLock = ReentrantLock()
    private val queueNotEmpty = queueLock.newCondition()
    private val queue = ArrayDeque<QueuedDecodeItem>(16)
    private val gate = VideoFrameGate()
    // Writers hold both locks so an item dequeued before a reset cannot reach the new surface.
    private var streamGeneration = 0L

    // Guards MediaCodec lifecycle and Surface attachment so detachSurface() synchronously stops
    // rendering before SurfaceHolder.Callback.surfaceDestroyed() returns.
    private val codecLock = ReentrantLock()

    @Volatile
    private var outputSurface: Surface? = null

    @Volatile
    private var running = false

    @Volatile
    private var released = false

    private var decodeThread: Thread? = null
    private var codec: MediaCodec? = null
    private var activeCodecConfig: VideoFrameGate.StreamConfig? = null
    private var activeCodecIsHardware: Boolean = false
    private var activeCodecName: String = ""
    private var consecutiveDecodeErrors: Int = 0

    // Hardware codecs that failed at least once in this session are blacklisted; once any
    // hardware failure is seen, selection prefers MediaCodec software decoders (OMX.google /
    // c2.android) instead of re-running create/configure on every frame. Guarded by codecLock.
    private val blacklistedCodecNames = mutableSetOf<String>()
    private var hardwareDecodeDisabled: Boolean = false

    // Rolling stats, guarded by codecLock.
    private var fpsWindowStartMs: Long = 0L
    private var fpsWindowFrames: Int = 0
    private var reportedWidth: Int = 0
    private var reportedHeight: Int = 0
    private var reportedScreen: Int = 0
    private var inputScreen: Int = 0
    private var reportedCodecName: String = "H.264"
    private var videoReady = false

    fun setExpectedSessionId(sessionId: ULong?) {
        codecLock.withLock {
            val sessionChanged = queueLock.withLock {
                val changed = gate.expectedSessionId != sessionId
                gate.setExpectedSessionId(sessionId)
                queue.clear()
                streamGeneration++
                changed
            }
            if (sessionChanged) {
                // A new session gets a fresh chance at hardware decode.
                blacklistedCodecNames.clear()
                hardwareDecodeDisabled = false
                resetCodecStatsLocked()
            }
        }
    }

    fun attachSurface(surface: Surface) {
        if (released || !surface.isValid) return
        val requestIdr = codecLock.withLock {
            if (outputSurface === surface) return
            outputSurface = surface
            resetRenderStatsLocked()
            val existing = codec
            if (existing != null && runCatching { existing.setOutputSurface(surface) }.isSuccess) {
                false
            } else {
                releaseCodecLocked()
                queueLock.withLock {
                    queue.clear()
                    streamGeneration++
                    gate.requireIdr(nowMs())
                }
            }
        }
        ensureDecodeThreadStarted()
        if (requestIdr) onForceIdrNeeded()
    }

    fun detachSurface() {
        // Synchronously stop rendering to the Surface before returning to surfaceDestroyed().
        codecLock.withLock {
            outputSurface = null
            resetCodecStatsLocked()
            queueLock.withLock {
                queue.clear()
                streamGeneration++
                gate.requireIdr(nowMs())
            }
        }
    }

    fun resetSession() {
        codecLock.withLock {
            queueLock.withLock {
                queue.clear()
                streamGeneration++
                gate.resetStreamState()
            }
            resetCodecStatsLocked()
        }
    }

    /**
     * Thread-safe entry point accepting parsed [VideoFrame]s directly from [com.nyadesk.android.core.NetTransport].
     */
    fun enqueueFrame(frame: VideoFrame) {
        if (released) return
        val now = nowMs()
        var triggerIdr = false

        queueLock.withLock {
            val oldestAge = queue.firstOrNull()?.let { (now - it.enqueuedAtMs).coerceAtLeast(0L) } ?: 0L
            when (val decision = gate.evaluate(frame, now, queue.size, oldestAge)) {
                is VideoFrameGate.Decision.Drop -> {
                    if (decision.reason == VideoFrameGate.DropReason.QUEUE_OVERFLOW) {
                        queue.clear()
                    }
                    triggerIdr = decision.requestForceIdr
                }

                is VideoFrameGate.Decision.ConfigOnly -> {
                    triggerIdr = decision.requestForceIdr
                }

                is VideoFrameGate.Decision.Decode -> {
                    if (decision.clearQueueFirst) {
                        queue.clear()
                    }
                    queue.addLast(
                        QueuedDecodeItem(
                            payload = decision.payload,
                            ptsUs = frame.ptsUs.toLong() and Long.MAX_VALUE,
                            isKeyframe = decision.isKeyframe,
                            screen = frame.screen,
                            config = decision.config,
                            csd = decision.csd,
                            needsReconfigure = decision.needsReconfigure,
                            enqueuedAtMs = now,
                            streamGeneration = streamGeneration,
                        ),
                    )
                    queueNotEmpty.signal()
                    triggerIdr = decision.requestForceIdr
                }
            }
        }

        if (triggerIdr) {
            onForceIdrNeeded()
        }
    }

    /**
     * Convenience entry point accepting raw 30-byte header + Annex-B payload bytes.
     */
    fun enqueueRawPacket(rawPacket: ByteArray) {
        if (rawPacket.size <= VideoFrame.HEADER_SIZE) return
        val frame = runCatching { VideoFrame.parse(rawPacket) }.getOrNull() ?: return
        enqueueFrame(frame)
    }

    fun release() {
        released = true
        running = false
        queueLock.withLock {
            queue.clear()
            queueNotEmpty.signalAll()
        }
        val thread = decodeThread
        decodeThread = null
        if (thread != null && thread !== Thread.currentThread()) {
            runCatching { thread.join(500L) }
        }
        codecLock.withLock {
            outputSurface = null
            resetCodecStatsLocked()
        }
    }

    private fun ensureDecodeThreadStarted() {
        if (running || released) return
        synchronized(this) {
            if (running || released) return
            running = true
            decodeThread = Thread(::decodeLoop, "NyaDeskVideoDecoder").apply {
                priority = Thread.MAX_PRIORITY
                isDaemon = true
                start()
            }
        }
    }

    private fun decodeLoop() {
        val bufferInfo = MediaCodec.BufferInfo()
        while (running && !released) {
            val item: QueuedDecodeItem? = queueLock.withLock {
                if (queue.isEmpty()) {
                    // Wake periodically so any buffered output frames drain with minimal latency.
                    runCatching { queueNotEmpty.awaitNanos(12_000_000L) }
                }
                if (!running || released) null else queue.removeFirstOrNull()
            }

            if (!running || released) break

            if (item == null) {
                drainOutputsSafely(bufferInfo, timeoutUs = 0L)
                continue
            }

            var triggerIdr = false
            codecLock.withLock {
                val surface = outputSurface
                if (item.streamGeneration != streamGeneration || surface == null || !surface.isValid) {
                    return@withLock
                }

                val needsStart = codec == null ||
                    item.needsReconfigure ||
                    activeCodecConfig != item.config

                if (needsStart) {
                    if (!configureCodecLocked(item.config, item.csd, surface)) {
                        consecutiveDecodeErrors++
                        triggerIdr = queueLock.withLock { gate.requireIdr(nowMs()) }
                        return@withLock
                    }
                }

                val activeCodec = codec ?: return@withLock
                try {
                    val fed = feedInputLocked(activeCodec, item, bufferInfo)
                    drainOutputsLocked(activeCodec, bufferInfo, timeoutUs = 0L)
                    if (!fed && item.isKeyframe) {
                        triggerIdr = queueLock.withLock { gate.requireIdr(nowMs()) }
                    } else if (fed) {
                        consecutiveDecodeErrors = 0
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "MediaCodec decode error: ${e.message}")
                    consecutiveDecodeErrors++
                    if (activeCodecIsHardware) {
                        // Never keep retrying a failing hardware codec per frame: blacklist it
                        // and reconfigure onto the software fallback at the next keyframe.
                        blacklistHardwareCodecLocked(activeCodecName)
                        releaseCodecLocked()
                        consecutiveDecodeErrors = 0
                        triggerIdr = queueLock.withLock {
                            queue.clear()
                            gate.requireIdr(nowMs())
                        }
                    } else if (consecutiveDecodeErrors >= MAX_CONSECUTIVE_ERRORS || e is MediaCodec.CodecException) {
                        releaseCodecLocked()
                        consecutiveDecodeErrors = 0
                        triggerIdr = queueLock.withLock {
                            queue.clear()
                            gate.requireIdr(nowMs())
                        }
                    }
                }
            }

            if (triggerIdr) {
                onForceIdrNeeded()
            }
        }
    }

    private fun configureCodecLocked(
        config: VideoFrameGate.StreamConfig,
        csd: AnnexBParser.ExtractedCsd?,
        surface: Surface,
    ): Boolean {
        releaseCodecLocked()
        val mime = AnnexBParser.codecMimeType(config.codecId)
        val selected = selectDecoder(mime)
        val created = try {
            if (selected != null) {
                activeCodecIsHardware = selected.second
                MediaCodec.createByCodecName(selected.first)
            } else {
                activeCodecIsHardware = false
                MediaCodec.createDecoderByType(mime)
            }
        } catch (e: Exception) {
            Log.e(TAG, "Failed to create decoder for $mime: ${e.message}", e)
            if (selected != null && selected.second) {
                blacklistHardwareCodecLocked(selected.first)
            }
            return false
        }
        activeCodecName = created.name

        val configured = tryConfigure(created, mime, config, csd, surface, includeLowLatencyHints = true) ||
            tryConfigure(created, mime, config, csd, surface, includeLowLatencyHints = false)

        if (!configured) {
            runCatching { created.release() }
            if (activeCodecIsHardware) {
                blacklistHardwareCodecLocked(activeCodecName)
            }
            return false
        }

        return try {
            created.start()
            codec = created
            activeCodecConfig = config
            reportedWidth = config.width
            reportedHeight = config.height
            reportedCodecName = AnnexBParser.codecDisplayName(config.codecId)
            publishStats(fps = _stats.value.decodeFps)
            Log.i(
                TAG,
                "Configured MediaCodec ($mime, hw=$activeCodecIsHardware, ${config.width}x${config.height}, " +
                    "bt709=${config.bt709}, fullRange=${config.fullRange})",
            )
            true
        } catch (e: Exception) {
            Log.e(TAG, "Failed to start MediaCodec for $mime: ${e.message}", e)
            runCatching { created.release() }
            if (activeCodecIsHardware) {
                blacklistHardwareCodecLocked(activeCodecName)
            }
            false
        }
    }

    private fun tryConfigure(
        mediaCodec: MediaCodec,
        mime: String,
        config: VideoFrameGate.StreamConfig,
        csd: AnnexBParser.ExtractedCsd?,
        surface: Surface,
        includeLowLatencyHints: Boolean,
    ): Boolean {
        return try {
            val format = MediaFormat.createVideoFormat(mime, config.width, config.height).apply {
                setInteger(
                    MediaFormat.KEY_COLOR_STANDARD,
                    if (config.bt709) MediaFormat.COLOR_STANDARD_BT709 else MediaFormat.COLOR_STANDARD_BT601_NTSC,
                )
                setInteger(
                    MediaFormat.KEY_COLOR_RANGE,
                    if (config.fullRange) MediaFormat.COLOR_RANGE_FULL else MediaFormat.COLOR_RANGE_LIMITED,
                )
                setInteger(MediaFormat.KEY_COLOR_TRANSFER, MediaFormat.COLOR_TRANSFER_SDR_VIDEO)

                if (csd?.csd0 != null) {
                    setByteBuffer("csd-0", ByteBuffer.wrap(csd.csd0))
                }
                if (csd?.csd1 != null) {
                    setByteBuffer("csd-1", ByteBuffer.wrap(csd.csd1))
                }

                if (includeLowLatencyHints) {
                    setInteger(MediaFormat.KEY_PRIORITY, 0) // Real-time priority
                    setInteger(MediaFormat.KEY_OPERATING_RATE, 240)
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                    } else {
                        // Vendor low-latency hints on API 26..29
                        setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
                        setInteger("vendor.qti-ext-dec-picture-order.enable", 1)
                        setInteger("vendor.low-latency.enable", 1)
                        setInteger("vendor.hisi-ext-low-latency-video-dec.video-scene-for-low-latency-req", 1)
                    }
                }
            }
            mediaCodec.configure(format, surface, null, 0)
            true
        } catch (e: Exception) {
            if (includeLowLatencyHints) {
                Log.w(TAG, "Low-latency configure failed for $mime, retrying standard format: ${e.message}")
            } else {
                Log.e(TAG, "Standard configure failed for $mime: ${e.message}", e)
            }
            runCatching { mediaCodec.reset() }
            false
        }
    }

    private fun feedInputLocked(
        activeCodec: MediaCodec,
        item: QueuedDecodeItem,
        bufferInfo: MediaCodec.BufferInfo,
    ): Boolean {
        var inputIndex = activeCodec.dequeueInputBuffer(INPUT_TIMEOUT_US)
        if (inputIndex < 0) {
            // Drain pending output buffers once in case full output buffers are stalling input acquisition.
            drainOutputsLocked(activeCodec, bufferInfo, timeoutUs = 0L)
            inputIndex = activeCodec.dequeueInputBuffer(INPUT_TIMEOUT_US)
            if (inputIndex < 0) return false
        }

        val inputBuffer = activeCodec.getInputBuffer(inputIndex) ?: return false
        inputBuffer.clear()
        if (item.payload.size > inputBuffer.capacity()) {
            Log.w(TAG, "Dropping oversized frame (${item.payload.size} > ${inputBuffer.capacity()})")
            activeCodec.queueInputBuffer(inputIndex, 0, 0, item.ptsUs, 0)
            return false
        }
        inputBuffer.put(item.payload)
        val flags = if (item.isKeyframe) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
        activeCodec.queueInputBuffer(inputIndex, 0, item.payload.size, item.ptsUs, flags)
        inputScreen = item.screen
        return true
    }

    private fun drainOutputsSafely(bufferInfo: MediaCodec.BufferInfo, timeoutUs: Long) {
        codecLock.withLock {
            val activeCodec = codec ?: return
            if (outputSurface == null) return
            runCatching {
                drainOutputsLocked(activeCodec, bufferInfo, timeoutUs)
            }
        }
    }

    private fun drainOutputsLocked(
        activeCodec: MediaCodec,
        bufferInfo: MediaCodec.BufferInfo,
        timeoutUs: Long,
    ) {
        var drained = 0
        while (drained < MAX_DRAIN_PER_CYCLE) {
            val outIndex = activeCodec.dequeueOutputBuffer(bufferInfo, timeoutUs)
            when {
                outIndex >= 0 -> {
                    val render = bufferInfo.size > 0 && (bufferInfo.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0
                    activeCodec.releaseOutputBuffer(outIndex, render)
                    drained++
                    if (render) recordDecodedFrame()
                }

                outIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    val fmt = activeCodec.outputFormat
                    val w = extractFormatWidth(fmt)
                    val h = extractFormatHeight(fmt)
                    if (w > 0 && h > 0) {
                        reportedWidth = w
                        reportedHeight = h
                        publishStats(fps = _stats.value.decodeFps)
                    }
                }

                else -> break
            }
        }
    }

    private fun recordDecodedFrame() {
        val publishReady = !videoReady || reportedScreen != inputScreen
        videoReady = true
        reportedScreen = inputScreen
        val now = nowMs()
        if (fpsWindowStartMs == 0L) {
            fpsWindowStartMs = now
        }
        fpsWindowFrames++
        val elapsed = now - fpsWindowStartMs
        if (elapsed >= 1000L) {
            val fps = (fpsWindowFrames * 1000f) / elapsed.toFloat()
            fpsWindowFrames = 0
            fpsWindowStartMs = now
            publishStats(fps = fps)
        } else if (publishReady) {
            publishStats(fps = _stats.value.decodeFps)
        }
    }

    private fun publishStats(fps: Float) {
        _stats.value = VideoDecoderStats(
            videoWidth = reportedWidth,
            videoHeight = reportedHeight,
            decodeFps = fps,
            codecName = reportedCodecName,
            currentScreen = reportedScreen,
            isHardwareAccelerated = activeCodecIsHardware,
            videoReady = videoReady,
        )
    }

    private fun resetRenderStatsLocked() {
        videoReady = false
        fpsWindowStartMs = 0L
        fpsWindowFrames = 0
        publishStats(fps = 0f)
    }

    private fun resetCodecStatsLocked() {
        releaseCodecLocked()
        reportedWidth = 0
        reportedHeight = 0
        reportedScreen = 0
        inputScreen = 0
        reportedCodecName = "H.264"
        resetRenderStatsLocked()
    }

    private fun releaseCodecLocked() {
        val active = codec
        codec = null
        activeCodecConfig = null
        activeCodecIsHardware = false
        activeCodecName = ""
        if (active != null) {
            runCatching { active.stop() }
            runCatching { active.release() }
            resetRenderStatsLocked()
        }
    }

    private fun blacklistHardwareCodecLocked(name: String) {
        if (!activeCodecIsHardware) return
        hardwareDecodeDisabled = true
        if (name.isNotEmpty() && blacklistedCodecNames.add(name)) {
            Log.w(TAG, "Hardware decoder $name failed; forcing software decode fallback")
        }
    }

    private fun selectDecoder(mime: String): Pair<String, Boolean>? {
        val list = runCatching { MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos }
            .getOrNull() ?: return null

        var bestHw: String? = null
        var bestHwLowLatency: String? = null
        var bestSw: String? = null

        for (info in list) {
            if (info.isEncoder) continue
            if (!info.supportedTypes.any { it.equals(mime, ignoreCase = true) }) continue
            if (info.name in blacklistedCodecNames) continue

            val isHw = isHardwareCodec(info)
            val supportsLowLatency = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && runCatching {
                info.getCapabilitiesForType(mime)
                    .isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)
            }.getOrDefault(false)

            when {
                isHw && !hardwareDecodeDisabled && supportsLowLatency && bestHwLowLatency == null ->
                    bestHwLowLatency = info.name
                isHw && !hardwareDecodeDisabled && bestHw == null -> bestHw = info.name
                !isHw && bestSw == null -> bestSw = info.name
            }
        }

        return when {
            bestHwLowLatency != null -> bestHwLowLatency to true
            bestHw != null -> bestHw to true
            bestSw != null -> bestSw to false
            else -> null
        }
    }

    private fun isHardwareCodec(info: MediaCodecInfo): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            return info.isHardwareAccelerated && !info.isSoftwareOnly
        }
        val lower = info.name.lowercase()
        val software = lower.startsWith("omx.google.") ||
            lower.startsWith("c2.android.") ||
            lower.contains(".sw.") ||
            lower.contains("software")
        return !software
    }

    private fun extractFormatWidth(format: MediaFormat): Int {
        if (format.containsKey("crop-right") && format.containsKey("crop-left")) {
            return format.getInteger("crop-right") - format.getInteger("crop-left") + 1
        }
        return if (format.containsKey(MediaFormat.KEY_WIDTH)) format.getInteger(MediaFormat.KEY_WIDTH) else 0
    }

    private fun extractFormatHeight(format: MediaFormat): Int {
        if (format.containsKey("crop-bottom") && format.containsKey("crop-top")) {
            return format.getInteger("crop-bottom") - format.getInteger("crop-top") + 1
        }
        return if (format.containsKey(MediaFormat.KEY_HEIGHT)) format.getInteger(MediaFormat.KEY_HEIGHT) else 0
    }

    private fun nowMs(): Long = SystemClock.elapsedRealtime()

    companion object {
        private const val TAG = "NyaDeskVideoDecoder"
        private const val INPUT_TIMEOUT_US = 8_000L
        private const val MAX_DRAIN_PER_CYCLE = 8
        private const val MAX_CONSECUTIVE_ERRORS = 3
    }
}
