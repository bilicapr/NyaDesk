package com.nyadesk.android.host

import android.content.Context
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.projection.MediaProjection
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.DisplayMetrics
import android.util.Log
import android.view.Display
import android.view.Surface
import android.view.WindowManager
import com.nyadesk.android.core.VideoFrame
import java.nio.ByteBuffer
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock
import kotlin.math.max

/**
 * Capture and hardware encoding configuration for an active Android host session.
 */
data class HostEncoderConfig(
    val codec: String = "h264",
    val resolutionPreset: String = "auto",
    val fps: Int = 60,
    val bitrateKbps: Int = 8000,
    val screen: Int = 0,
) {
    val codecId: Int
        get() = if (codec.equals("hevc", ignoreCase = true)) {
            VideoFrame.CODEC_HEVC
        } else {
            VideoFrame.CODEC_H264
        }

    val mimeType: String
        get() = if (codecId == VideoFrame.CODEC_HEVC) {
            MediaFormat.MIMETYPE_VIDEO_HEVC
        } else {
            MediaFormat.MIMETYPE_VIDEO_AVC
        }

    val clampedFps: Int
        get() = fps.coerceIn(1, 240)

    val clampedBitrateBps: Int
        get() = (bitrateKbps.coerceIn(200, 500_000).toLong() * 1000L)
            .coerceAtMost(Int.MAX_VALUE.toLong())
            .toInt()
}

data class EncoderStatsSnapshot(
    val encodedFrames: Long,
    val txBytes: Long,
    val droppedFrames: Long,
    val width: Int,
    val height: Int,
    val activeBitrateBps: Int,
)

/**
 * Zero-copy screen capture & hardware encoder pipeline:
 * `MediaProjection` -> `VirtualDisplay` -> `MediaCodec` input `Surface` -> Annex-B -> 30-byte LE packet.
 */
class ScreenCaptureEncoder(
    private val context: Context,
    private val sessionId: ULong,
    private val mediaProjection: MediaProjection,
    initialConfig: HostEncoderConfig,
    private val sendRawPacket: (ByteArray) -> Boolean,
    private val onDimensionsChanged: (width: Int, height: Int) -> Unit = { _, _ -> },
    private val onFatalError: (String) -> Unit = {},
) {
    private val lock = Any()
    private val running = AtomicBoolean(false)
    private val reconfiguring = AtomicBoolean(false)
    private val mainHandler = Handler(Looper.getMainLooper())

    // Serializes every MediaCodec call (dequeue/feed/params/stop/release) against the drain thread.
    // Acquisition order is always codecOpLock -> lock to avoid inversion with [drainLoop].
    private val codecOpLock = ReentrantLock()

    @Volatile
    private var config: HostEncoderConfig = initialConfig

    @Volatile
    private var currentBitrateBps: Int = initialConfig.clampedBitrateBps

    @Volatile
    private var actualCodecId: Int = initialConfig.codecId

    @Volatile
    private var encodeWidth: Int = 0

    @Volatile
    private var encodeHeight: Int = 0

    @Volatile
    private var sourceWidth: Int = 0

    @Volatile
    private var sourceHeight: Int = 0

    @Volatile
    private var densityDpi: Int = DisplayMetrics.DENSITY_DEFAULT

    private var packetizer: VideoPacketizer = VideoPacketizer(
        sessionId = sessionId,
        codecId = initialConfig.codecId,
        bt709 = true,
        fullRange = false,
    )

    private var codec: MediaCodec? = null
    private var inputSurface: Surface? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var drainThread: Thread? = null

    private var startElapsedUs: Long = 0L
    private var lastPtsUs: Long = -1L

    private val encodedFramesCounter = AtomicLong(0L)
    private val txBytesCounter = AtomicLong(0L)
    private val droppedFramesCounter = AtomicLong(0L)

    // F-32 (AND-HOST-02): MediaProjection/Display callbacks arrive on the main looper. They
    // must never rebuild MediaCodec or join the drain thread there, so every callback only
    // hands work to this single encoder-owned thread. Resize requests are coalesced to the
    // latest size so a rotation burst (display change + captured-content resize) triggers at
    // most one reconfigure per settled size.
    @Volatile
    private var controlExecutor: ExecutorService? = null
    private val pendingResize = AtomicLong(0L)
    private val resizeScheduled = AtomicBoolean(false)

    /** F-33: lets the session manager detect an encoder that stopped on its own. */
    val isRunning: Boolean
        get() = running.get()

    private val displayManager: DisplayManager? =
        context.getSystemService(DisplayManager::class.java)

    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() {
            Log.i(TAG, "MediaProjection stopped during active capture (session=$sessionId)")
            enqueueControl { stop() }
        }

        override fun onCapturedContentResize(width: Int, height: Int) {
            if (width >= ResolutionScaler.MIN_DIMENSION && height >= ResolutionScaler.MIN_DIMENSION) {
                enqueueResize(width, height)
            }
        }
    }

    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) {}
        override fun onDisplayRemoved(displayId: Int) {}
        override fun onDisplayChanged(displayId: Int) {
            if (displayId == Display.DEFAULT_DISPLAY && running.get()) {
                enqueueControl {
                    if (!running.get()) return@enqueueControl
                    val (w, h, dpi) = queryDisplayMetrics()
                    densityDpi = dpi
                    handleSourceResize(w, h)
                }
            }
        }
    }

    private fun enqueueControl(task: () -> Unit) {
        val executor = controlExecutor ?: return
        runCatching { executor.execute(task) }
            .onFailure { Log.w(TAG, "Dropping encoder control task: ${it.message}") }
    }

    private fun enqueueResize(width: Int, height: Int) {
        if (!running.get()) return
        pendingResize.set((width.toLong() shl 32) or (height.toLong() and 0xffffffffL))
        scheduleResizeDrain()
    }

    private fun scheduleResizeDrain() {
        if (resizeScheduled.compareAndSet(false, true)) {
            enqueueControl { drainPendingResizes() }
        }
    }

    /** Runs only on [controlExecutor]; serializes all reconfigure work against [stop]. */
    private fun drainPendingResizes() {
        try {
            while (running.get()) {
                val packed = pendingResize.getAndSet(0L)
                if (packed == 0L) break
                val w = (packed ushr 32).toInt()
                val h = (packed and 0xffffffffL).toInt()
                if (w >= ResolutionScaler.MIN_DIMENSION && h >= ResolutionScaler.MIN_DIMENSION) {
                    handleSourceResize(w, h)
                }
            }
        } finally {
            resizeScheduled.set(false)
            // A resize that arrived after the last poll must not be lost.
            if (pendingResize.get() != 0L && running.get()) scheduleResizeDrain()
        }
    }

    fun start(): Result<Unit> {
        if (!running.compareAndSet(false, true)) {
            return Result.success(Unit)
        }
        pendingResize.set(0L)
        resizeScheduled.set(false)
        controlExecutor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "nyadesk-host-ctl-$sessionId").apply { isDaemon = true }
        }
        return runCatching {
            val (srcW, srcH, dpi) = queryDisplayMetrics()
            sourceWidth = srcW
            sourceHeight = srcH
            densityDpi = dpi
            startElapsedUs = SystemClock.elapsedRealtimeNanos() / 1000L
            lastPtsUs = -1L

            mediaProjection.registerCallback(projectionCallback, mainHandler)
            displayManager?.registerDisplayListener(displayListener, mainHandler)

            val (encW, encH) = ResolutionScaler.computeForPreset(srcW, srcH, config.resolutionPreset)
            codecOpLock.withLock {
                startCodecAndDisplayLocked(encW, encH, createVirtualDisplay = true)
            }

            val thread = Thread(::drainLoop, "nyadesk-host-enc-$sessionId").apply {
                priority = Thread.MAX_PRIORITY
                start()
            }
            drainThread = thread
            Log.i(
                TAG,
                "Started capture encoder session=$sessionId ${encW}x${encH}@${config.clampedFps}fps " +
                    "bitrate=${currentBitrateBps / 1000}kbps codecId=$actualCodecId",
            )
            Unit
        }.onFailure { err ->
            Log.e(TAG, "Failed to start ScreenCaptureEncoder: ${err.message}", err)
            stop()
        }
    }

    fun requestKeyFrame() {
        codecOpLock.withLock {
            synchronized(lock) {
                val c = codec ?: return
                val params = Bundle().apply {
                    putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0)
                }
                runCatching { c.setParameters(params) }
                    .onFailure { Log.w(TAG, "requestKeyFrame failed: ${it.message}") }
            }
        }
    }

    fun updateBitrate(bitrateBps: Int) {
        val clamped = bitrateBps.coerceIn(100_000, 500_000_000)
        currentBitrateBps = clamped
        codecOpLock.withLock {
            synchronized(lock) {
                val c = codec ?: return
                val params = Bundle().apply {
                    putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, clamped)
                }
                runCatching { c.setParameters(params) }
                    .onFailure { Log.w(TAG, "updateBitrate($clamped) failed: ${it.message}") }
            }
        }
    }

    fun updateConfig(newConfig: HostEncoderConfig) {
        val prev = config
        config = newConfig
        currentBitrateBps = newConfig.clampedBitrateBps

        if (!running.get()) return

        val (targetW, targetH) = ResolutionScaler.computeForPreset(
            sourceWidth.coerceAtLeast(ResolutionScaler.MIN_DIMENSION),
            sourceHeight.coerceAtLeast(ResolutionScaler.MIN_DIMENSION),
            newConfig.resolutionPreset,
        )
        val needsRebuild = targetW != encodeWidth ||
            targetH != encodeHeight ||
            newConfig.codecId != prev.codecId ||
            newConfig.clampedFps != prev.clampedFps

        if (needsRebuild) {
            reconfigureEncoder(targetW, targetH)
        } else {
            updateBitrate(currentBitrateBps)
            requestKeyFrame()
        }
    }

    fun takeStatsSnapshot(): EncoderStatsSnapshot {
        return EncoderStatsSnapshot(
            encodedFrames = encodedFramesCounter.getAndSet(0L),
            txBytes = txBytesCounter.getAndSet(0L),
            droppedFrames = droppedFramesCounter.getAndSet(0L),
            width = encodeWidth,
            height = encodeHeight,
            activeBitrateBps = currentBitrateBps,
        )
    }

    fun stop() {
        if (!running.compareAndSet(true, false)) {
            return
        }
        runCatching { mediaProjection.unregisterCallback(projectionCallback) }
        runCatching { displayManager?.unregisterDisplayListener(displayListener) }
        // No new control work after this point; a resize already in flight observes
        // running=false and leaves the codec untouched.
        runCatching { controlExecutor?.shutdown() }
        controlExecutor = null

        // Stop the drain thread before touching MediaCodec. The drain thread may be blocked
        // inside dequeueOutputBuffer; joining first ensures no MediaCodec call is in flight
        // when stop()/release() runs (vendor codecs can native-crash on cross-thread races).
        val threadToJoin = drainThread
        drainThread = null
        if (threadToJoin != null && threadToJoin !== Thread.currentThread()) {
            runCatching { threadToJoin.join(DRAIN_JOIN_TIMEOUT_MS) }
        }

        codecOpLock.withLock {
            synchronized(lock) {
                releaseCodecLocked()
                runCatching { virtualDisplay?.release() }
                virtualDisplay = null
            }
        }
        Log.i(TAG, "Stopped capture encoder session=$sessionId")
    }

    private fun handleSourceResize(newSrcW: Int, newSrcH: Int) {
        if (!running.get()) return
        if (newSrcW == sourceWidth && newSrcH == sourceHeight) return
        sourceWidth = newSrcW
        sourceHeight = newSrcH
        onDimensionsChanged(newSrcW, newSrcH)

        val (targetW, targetH) = ResolutionScaler.computeForPreset(
            newSrcW,
            newSrcH,
            config.resolutionPreset,
        )
        if (targetW != encodeWidth || targetH != encodeHeight) {
            Log.i(TAG, "Display resized to ${newSrcW}x${newSrcH}; reconfiguring encoder to ${targetW}x${targetH}")
            reconfigureEncoder(targetW, targetH)
        }
    }

    private fun reconfigureEncoder(newWidth: Int, newHeight: Int) {
        if (!running.get()) return
        reconfiguring.set(true)
        try {
            codecOpLock.withLock {
                synchronized(lock) {
                    if (!running.get()) return
                    releaseCodecLocked()
                    startCodecAndDisplayLocked(newWidth, newHeight, createVirtualDisplay = false)
                }
            }
        } catch (e: Exception) {
            Log.e(TAG, "Encoder reconfigure failed: ${e.message}", e)
            onFatalError("Encoder reconfigure failed: ${e.message}")
        } finally {
            reconfiguring.set(false)
        }
    }

    private fun startCodecAndDisplayLocked(width: Int, height: Int, createVirtualDisplay: Boolean) {
        val (createdCodec, resolvedCodecId, surface) = createConfiguredCodec(width, height)
        actualCodecId = resolvedCodecId
        encodeWidth = width
        encodeHeight = height
        codec = createdCodec
        inputSurface = surface
        packetizer.onEncoderReconfigured(resolvedCodecId)

        val existingDisplay = virtualDisplay
        if (!createVirtualDisplay && existingDisplay != null) {
            val reused = runCatching {
                existingDisplay.resize(width, height, densityDpi)
                existingDisplay.surface = surface
                true
            }.getOrDefault(false)
            if (!reused) {
                runCatching { existingDisplay.release() }
                virtualDisplay = createVirtualDisplay(width, height, surface)
            }
        } else {
            runCatching { existingDisplay?.release() }
            virtualDisplay = createVirtualDisplay(width, height, surface)
        }
        onDimensionsChanged(sourceWidth, sourceHeight)
    }

    private fun createVirtualDisplay(width: Int, height: Int, surface: Surface): VirtualDisplay {
        return mediaProjection.createVirtualDisplay(
            "NyaDesk-Host-$sessionId",
            width,
            height,
            densityDpi,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
            surface,
            null,
            mainHandler,
        ) ?: throw IllegalStateException("MediaProjection.createVirtualDisplay returned null")
    }

    private fun createConfiguredCodec(width: Int, height: Int): Triple<MediaCodec, Int, Surface> {
        val requestedHevc = config.codecId == VideoFrame.CODEC_HEVC
        if (requestedHevc) {
            val hevcResult = runCatching {
                configureSingleCodec(MediaFormat.MIMETYPE_VIDEO_HEVC, width, height)
            }
            if (hevcResult.isSuccess) {
                val (c, s) = hevcResult.getOrThrow()
                return Triple(c, VideoFrame.CODEC_HEVC, s)
            }
            Log.w(TAG, "HEVC encoder unavailable (${hevcResult.exceptionOrNull()?.message}); falling back to H.264")
        }
        val (avcCodec, avcSurface) = configureSingleCodec(MediaFormat.MIMETYPE_VIDEO_AVC, width, height)
        return Triple(avcCodec, VideoFrame.CODEC_H264, avcSurface)
    }

    private fun configureSingleCodec(mimeType: String, width: Int, height: Int): Pair<MediaCodec, Surface> {
        val encoder = MediaCodec.createEncoderByType(mimeType)
        try {
            val baseFormat = buildMediaFormat(mimeType, width, height, includeLowLatencyHints = true)
            val configured = runCatching {
                encoder.configure(baseFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                true
            }.getOrElse {
                Log.w(TAG, "Low-latency MediaFormat rejected for $mimeType; retrying minimal format")
                val minimalFormat = buildMediaFormat(mimeType, width, height, includeLowLatencyHints = false)
                encoder.configure(minimalFormat, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                true
            }
            check(configured)
            val surface = encoder.createInputSurface()
            encoder.start()
            return encoder to surface
        } catch (e: Exception) {
            runCatching { encoder.release() }
            throw e
        }
    }

    private fun buildMediaFormat(
        mimeType: String,
        width: Int,
        height: Int,
        includeLowLatencyHints: Boolean,
    ): MediaFormat {
        val fps = config.clampedFps
        return MediaFormat.createVideoFormat(mimeType, width, height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, currentBitrateBps)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, IDR_INTERVAL_SECONDS)
            // Repeat last frame if static after 100ms so late joiners / IDR requests deliver promptly.
            setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, REPEAT_PREVIOUS_FRAME_US)
            setInteger(MediaFormat.KEY_COLOR_STANDARD, MediaFormat.COLOR_STANDARD_BT709)
            setInteger(MediaFormat.KEY_COLOR_RANGE, MediaFormat.COLOR_RANGE_LIMITED)

            if (includeLowLatencyHints) {
                setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR)
                setInteger(MediaFormat.KEY_PRIORITY, 0) // real-time priority
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                }
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
                }
            }
        }
    }

    private fun drainLoop() {
        val bufferInfo = MediaCodec.BufferInfo()
        var consecutiveErrors = 0

        while (running.get()) {
            if (reconfiguring.get()) {
                SystemClock.sleep(10L)
                continue
            }

            var rawPacketToSend: ByteArray? = null
            var noCodec = false
            var fatalMessage: String? = null

            // Hold codecOpLock only while touching MediaCodec + packetizer state; network
            // delivery happens after unlock so stop()/reconfigure() are never blocked on send().
            codecOpLock.lock()
            try {
                val (currentCodec, frameWidth, frameHeight) = synchronized(lock) {
                    Triple(codec, encodeWidth, encodeHeight)
                }
                if (currentCodec == null) {
                    noCodec = true
                } else {
                    var outputIndex = -1
                    try {
                        outputIndex = currentCodec.dequeueOutputBuffer(bufferInfo, DEQUEUE_TIMEOUT_US)
                        consecutiveErrors = 0
                    } catch (e: IllegalStateException) {
                        if (running.get() && !reconfiguring.get()) {
                            consecutiveErrors += 1
                            if (consecutiveErrors >= MAX_CONSECUTIVE_CODEC_ERRORS) {
                                Log.e(TAG, "Encoder fatal IllegalStateException: ${e.message}", e)
                                fatalMessage = "Hardware encoder error: ${e.message}"
                            } else {
                                SystemClock.sleep(20L)
                            }
                        }
                    } catch (e: Exception) {
                        if (running.get() && !reconfiguring.get()) {
                            Log.e(TAG, "Encoder drain error: ${e.message}", e)
                            fatalMessage = "Hardware encoder error: ${e.message}"
                        }
                    }

                    if (fatalMessage == null) {
                        when {
                            outputIndex == MediaCodec.INFO_TRY_AGAIN_LATER -> Unit
                            outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                                runCatching {
                                    extractCsdFromFormat(currentCodec.outputFormat)
                                }
                            }
                            outputIndex >= 0 -> {
                                try {
                                    if (!reconfiguring.get()) {
                                        rawPacketToSend = copyOutputPacketLocked(
                                            currentCodec,
                                            outputIndex,
                                            bufferInfo,
                                            frameWidth,
                                            frameHeight,
                                        )
                                    }
                                } finally {
                                    runCatching { currentCodec.releaseOutputBuffer(outputIndex, false) }
                                }
                            }
                        }
                    }
                }
            } finally {
                codecOpLock.unlock()
            }

            if (fatalMessage != null) {
                onFatalError(fatalMessage)
                break
            }
            if (noCodec) {
                SystemClock.sleep(10L)
                continue
            }
            val rawPacket = rawPacketToSend ?: continue
            encodedFramesCounter.incrementAndGet()
            if (sendRawPacket(rawPacket)) {
                txBytesCounter.addAndGet(rawPacket.size.toLong())
            } else {
                droppedFramesCounter.incrementAndGet()
            }
        }
    }

    private fun extractCsdFromFormat(format: MediaFormat) {
        val csd0 = format.getByteBuffer("csd-0")?.toByteArrayCopy()
            ?.takeIf { it.isNotEmpty() }
            ?.let { VideoPacketizer.ensureAnnexBPrefix(it) }
        val csd1 = format.getByteBuffer("csd-1")?.toByteArrayCopy()
            ?.takeIf { it.isNotEmpty() }
            ?.let { VideoPacketizer.ensureAnnexBPrefix(it) }
        if (csd0 != null) {
            val combined = if (csd1 != null) {
                ByteArray(csd0.size + csd1.size).also { dst ->
                    System.arraycopy(csd0, 0, dst, 0, csd0.size)
                    System.arraycopy(csd1, 0, dst, csd0.size, csd1.size)
                }
            } else {
                csd0
            }
            if (!packetizer.hasCachedConfig) {
                packetizer.updateCodecConfig(combined)
            }
        }
    }

    /**
     * Copies the output buffer into an Annex-B packet while [codecOpLock] is held.
     * Sending is intentionally left to the caller so no lock is held during transport IO.
     */
    private fun copyOutputPacketLocked(
        activeCodec: MediaCodec,
        outputIndex: Int,
        info: MediaCodec.BufferInfo,
        frameWidth: Int,
        frameHeight: Int,
    ): ByteArray? {
        if (info.size <= 0) return null
        val outputBuffer = activeCodec.getOutputBuffer(outputIndex) ?: return null
        outputBuffer.position(info.offset)
        outputBuffer.limit(info.offset + info.size)

        val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
        val isKeyframe = (info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0

        if (isConfig) {
            // Codec config is consumed internally and never reaches the wire, so the extra
            // copy here is unavoidable and rare (once per format change).
            val payload = ByteArray(info.size)
            outputBuffer.get(payload)
            packetizer.packetize(
                nalBytes = payload,
                width = frameWidth,
                height = frameHeight,
                screen = config.screen,
                ptsUs = 0uL,
                isKeyframe = isKeyframe,
                isCodecConfig = true,
            )
            return null
        }

        // Read the Annex-B prefix state and first NAL header byte straight from the codec
        // buffer, then let the packetizer reserve the exact packet layout. The payload is
        // copied once — from the codec buffer into the outgoing packet — instead of being
        // staged into an intermediate ByteArray and copied a second time.
        val available = outputBuffer.remaining()
        // Codec output may use either a 3-byte (00 00 01) or a 4-byte (00 00 00 01) start
        // code. Probe the leading bytes and let the packetizer's shared helper classify them,
        // so a 4-byte prefix is neither re-prepended nor mistaken for a zero NAL header
        // (which would hide inline SPS/PPS and force the cached config to be sent again).
        val probe = ByteArray(minOf(available, 4))
        outputBuffer.get(info.offset, probe, 0, probe.size)
        val headerLength = VideoPacketizer.annexBStartCodeLength(probe)
        val hasStartCode = headerLength > 0
        val headerOffset = info.offset + headerLength
        val firstHeaderByte = if (headerOffset < info.offset + available) {
            outputBuffer.get(headerOffset).toInt() and 0xFF
        } else {
            -1
        }

        val ptsUs = computeMonotonicPtsUs(info.presentationTimeUs).toULong()
        val slot = packetizer.preparePacket(
            nalSize = available,
            width = frameWidth,
            height = frameHeight,
            screen = config.screen,
            ptsUs = ptsUs,
            isKeyframe = isKeyframe,
            hasStartCode = hasStartCode,
            firstNalHeaderByte = firstHeaderByte,
        ) ?: return null

        outputBuffer.position(info.offset)
        outputBuffer.limit(info.offset + available)
        outputBuffer.get(slot.packet, slot.payloadOffset, available)
        return slot.packet
    }

    private fun computeMonotonicPtsUs(codecPtsUs: Long): Long {
        val candidate = if (codecPtsUs > 0L) {
            codecPtsUs
        } else {
            max(0L, (SystemClock.elapsedRealtimeNanos() / 1000L) - startElapsedUs)
        }
        val pts = if (lastPtsUs >= 0L && candidate <= lastPtsUs) {
            lastPtsUs + 1L
        } else {
            candidate
        }
        lastPtsUs = pts
        return pts
    }

    private fun releaseCodecLocked() {
        val c = codec
        val s = inputSurface
        codec = null
        inputSurface = null
        if (c != null) {
            runCatching { c.stop() }
            runCatching { c.release() }
        }
        if (s != null) {
            runCatching { s.release() }
        }
    }

    private fun queryDisplayMetrics(): Triple<Int, Int, Int> {
        val wm = context.getSystemService(WindowManager::class.java)
        val dpi = context.resources.displayMetrics.densityDpi.coerceAtLeast(DisplayMetrics.DENSITY_LOW)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && wm != null) {
            val bounds = wm.currentWindowMetrics.bounds
            if (bounds.width() > 0 && bounds.height() > 0) {
                return Triple(bounds.width(), bounds.height(), dpi)
            }
        }
        val dm = DisplayMetrics()
        @Suppress("DEPRECATION")
        wm?.defaultDisplay?.getRealMetrics(dm)
        val w = if (dm.widthPixels > 0) dm.widthPixels else context.resources.displayMetrics.widthPixels.coerceAtLeast(720)
        val h = if (dm.heightPixels > 0) dm.heightPixels else context.resources.displayMetrics.heightPixels.coerceAtLeast(1280)
        val resolvedDpi = if (dm.densityDpi > 0) dm.densityDpi else dpi
        return Triple(w, h, resolvedDpi)
    }

    private fun ByteBuffer.toByteArrayCopy(): ByteArray {
        val dup = duplicate()
        val arr = ByteArray(dup.remaining())
        dup.get(arr)
        return arr
    }

    companion object {
        private const val TAG = "ScreenCaptureEncoder"
        private const val IDR_INTERVAL_SECONDS = 60
        private const val REPEAT_PREVIOUS_FRAME_US = 100_000L
        private const val DEQUEUE_TIMEOUT_US = 20_000L
        private const val MAX_CONSECUTIVE_CODEC_ERRORS = 5
        private const val DRAIN_JOIN_TIMEOUT_MS = 1_500L
    }
}
