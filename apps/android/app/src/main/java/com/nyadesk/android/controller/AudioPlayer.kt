package com.nyadesk.android.controller

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import android.util.Log
import java.util.concurrent.LinkedBlockingDeque
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** Playback sink abstraction keeping queue/mute policy testable without `AudioTrack`. */
internal interface PcmSink {
    fun write(pcm: ByteArray): Int
    fun release()
}

internal fun interface PcmSinkFactory {
    fun create(sampleRate: Int, channels: Int): PcmSink?
}

/** Bounded frame queue that drops the oldest frame when full. */
internal class AudioFrameQueue(capacity: Int) {
    private val frames = LinkedBlockingDeque<ByteArray>(capacity.coerceAtLeast(1))

    fun offer(frame: ByteArray) {
        while (!frames.offerLast(frame)) {
            frames.pollFirst()
        }
    }

    fun poll(timeoutMs: Long): ByteArray? = frames.pollFirst(timeoutMs, TimeUnit.MILLISECONDS)

    fun clear() = frames.clear()

    val size: Int get() = frames.size
}

/**
 * Plays received remote system audio (s16le PCM) through a single [AudioTrack]
 * in stream mode. [onPcm] is called from the Go callback thread and only copies
 * the frame reference into a bounded queue; writing happens on a worker thread.
 */
class AudioPlayer internal constructor(
    queueCapacity: Int = DEFAULT_QUEUE_FRAMES,
    private val sinkFactory: PcmSinkFactory = PcmSinkFactory { sampleRate, channels ->
        AudioTrackSink.open(sampleRate, channels)
    },
) {
    private val queue = AudioFrameQueue(queueCapacity)
    private val muted = AtomicBoolean(false)

    private val stateLock = Any()

    @Volatile
    private var released = false

    @Volatile
    private var failed = false

    private var frameSampleRate = 0
    private var frameChannels = 0
    private var worker: Thread? = null

    val isMuted: Boolean get() = muted.get()

    /**
     * Enqueues one frame; returns false when dropped (muted, released, failed,
     * or parameters differ from the first frame that fixed the format).
     */
    fun onPcm(pcm: ByteArray, sampleRate: Int, channels: Int): Boolean {
        if (pcm.isEmpty() || sampleRate <= 0 || channels <= 0) return false
        if (muted.get() || released) return false
        synchronized(stateLock) {
            if (released || failed) return false
            if (frameSampleRate == 0) {
                frameSampleRate = sampleRate
                frameChannels = channels
            } else if (frameSampleRate != sampleRate || frameChannels != channels) {
                return false
            }
            if (worker == null) {
                worker = Thread(::workerLoop, "nyadesk-audio").apply {
                    isDaemon = true
                    start()
                }
            }
        }
        queue.offer(pcm)
        return true
    }

    fun setMuted(value: Boolean) {
        muted.set(value)
        if (value) queue.clear()
    }

    /** Drops buffered frames, e.g. when the remote session ends. */
    fun clearQueue() = queue.clear()

    fun release() {
        synchronized(stateLock) {
            if (released) return
            released = true
            worker?.interrupt()
            worker = null
        }
        queue.clear()
    }

    private fun workerLoop() {
        var sink: PcmSink? = null
        try {
            while (!released) {
                val frame: ByteArray? = try {
                    queue.poll(WORKER_POLL_MS)
                } catch (_: InterruptedException) {
                    return
                }
                if (frame == null) continue
                if (released) return
                if (muted.get() || failed) continue
                val active = sink ?: openSink()?.also { sink = it } ?: return
                runCatching { active.write(frame) }
            }
        } finally {
            sink?.release()
        }
    }

    private fun openSink(): PcmSink? {
        val sampleRate: Int
        val channels: Int
        synchronized(stateLock) {
            sampleRate = frameSampleRate
            channels = frameChannels
        }
        val sink = runCatching { sinkFactory.create(sampleRate, channels) }
            .getOrElse { error ->
                Log.w(TAG, "Audio playback unavailable: ${error.message}")
                null
            }
        if (sink == null) failed = true
        return sink
    }

    companion object {
        private const val TAG = "AudioPlayer"
        private const val DEFAULT_QUEUE_FRAMES = 16
        private const val WORKER_POLL_MS = 200L

        private val sharedInstance by lazy { AudioPlayer() }

        /** Process-wide player shared by the live engine and the Flutter bridge. */
        fun shared(): AudioPlayer = sharedInstance
    }
}

/**
 * `AudioTrack` sink: media usage, 16-bit PCM, stream mode, ~100 ms buffer.
 * Creation failures are reported by returning null so callers degrade to no-op.
 */
private class AudioTrackSink(private val track: AudioTrack) : PcmSink {
    override fun write(pcm: ByteArray): Int = track.write(pcm, 0, pcm.size)

    override fun release() {
        runCatching {
            track.pause()
            track.flush()
            track.release()
        }
    }

    companion object {
        private const val BYTES_PER_SAMPLE = 2
        private const val BUFFER_TARGET_MS = 100

        fun open(sampleRate: Int, channels: Int): PcmSink? {
            val channelMask = if (channels == 1) {
                AudioFormat.CHANNEL_OUT_MONO
            } else {
                AudioFormat.CHANNEL_OUT_STEREO
            }
            val minBytes = AudioTrack.getMinBufferSize(
                sampleRate,
                channelMask,
                AudioFormat.ENCODING_PCM_16BIT,
            )
            if (minBytes <= 0) {
                Log.w("AudioPlayer", "AudioTrack.getMinBufferSize failed: $minBytes")
                return null
            }
            val targetBytes = sampleRate * channels * BYTES_PER_SAMPLE * BUFFER_TARGET_MS / 1000
            val track = AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                        .build(),
                )
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setChannelMask(channelMask)
                        .setSampleRate(sampleRate)
                        .build(),
                )
                .setTransferMode(AudioTrack.MODE_STREAM)
                .setBufferSizeInBytes(maxOf(minBytes, targetBytes))
                .build()
            if (track.state != AudioTrack.STATE_INITIALIZED) {
                track.release()
                Log.w("AudioPlayer", "AudioTrack initialization failed")
                return null
            }
            track.play()
            return AudioTrackSink(track)
        }
    }
}
