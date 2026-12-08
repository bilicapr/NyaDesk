package com.nyadesk.android.host

import com.nyadesk.android.core.NetFeedbackEvent
import kotlin.math.min

/**
 * Per-interval network telemetry sample fed into [AbrController.evaluate].
 *
 * Matches `NyaDesk/host/src/capture.rs` (`NetFeedback` + `compute_net_feedback_sample`).
 */
data class NetFeedbackSample(
    val rttMs: Double = 0.0,
    val writeMs: Double = 0.0,
    val videoQueueLen: Int = 0,
    val droppedDelta: Long = 0L,
    val congested: Boolean = false,
    val seq: Long = 0L,
)

/**
 * Converts cumulative `dropped` counts emitted by `nyadesk-net` (`session.net_feedback`)
 * into per-interval deltas without underflowing on session/counter reset.
 */
class NetFeedbackDeltaTracker {
    private var lastSeq: Long = 0L
    private var lastDropped: Long = 0L
    private var latestSeq: Long = 0L
    private var latestEvent: NetFeedbackEvent? = null

    @Synchronized
    fun onEvent(event: NetFeedbackEvent) {
        latestSeq += 1L
        latestEvent = event
    }

    @Synchronized
    fun reset() {
        lastSeq = 0L
        lastDropped = 0L
        latestSeq = 0L
        latestEvent = null
    }

    @Synchronized
    fun takeSample(): NetFeedbackSample {
        val currentSeq = latestSeq
        val event = latestEvent ?: return NetFeedbackSample()
        if (currentSeq == lastSeq) {
            return NetFeedbackSample()
        }
        lastSeq = currentSeq
        val dropped = event.dropped.coerceAtLeast(0L)
        val droppedDelta = if (dropped >= lastDropped) {
            dropped - lastDropped
        } else {
            dropped
        }
        lastDropped = dropped
        return NetFeedbackSample(
            rttMs = sanitizeNonNegative(event.rttMs),
            writeMs = sanitizeNonNegative(event.writeMs),
            videoQueueLen = event.videoQueueLen.coerceAtLeast(0),
            droppedDelta = droppedDelta,
            congested = event.congested,
            seq = currentSeq,
        )
    }

    companion object {
        private fun sanitizeNonNegative(value: Double): Double =
            if (value.isFinite() && value > 0.0) value else 0.0
    }
}

/**
 * Adaptive Bitrate (ABR) controller matching `NyaDesk/host/src/capture.rs`:
 * - Requires [DOWN_STREAK_REQUIRED] consecutive congested 1 s samples before stepping down (x0.75).
 * - Enforces [COOLDOWN_MS] between bitrate changes and [UP_HOLD_MS] before ramping back up.
 * - Recovers smoothly by x1.15 after 3 clean active seconds (or 6 clean idle seconds).
 */
class AbrController(
    initialMaxBitrateBps: Int,
    nowMs: Long = 0L,
) {
    var userMaxBitrateBps: Int = initialMaxBitrateBps.coerceAtLeast(1)
        private set

    var currentBitrateBps: Int = userMaxBitrateBps
        private set

    private var cleanSecs: Int = 0
    private var lastChangeMs: Long = nowMs
    private var congestedStreak: Int = 0
    private var lastDownMs: Long? = null

    fun reset(userMaxBitrateBps: Int, nowMs: Long) {
        val clamped = userMaxBitrateBps.coerceAtLeast(1)
        this.userMaxBitrateBps = clamped
        this.currentBitrateBps = clamped
        this.cleanSecs = 0
        this.lastChangeMs = nowMs
        this.congestedStreak = 0
        this.lastDownMs = null
    }

    /**
     * Evaluates one 1-second telemetry window.
     *
     * @return new target bitrate in bps if the encoder should be reconfigured, or `null` if unchanged.
     */
    fun evaluate(
        nowMs: Long,
        localQueueWaitMs: Long = 0L,
        localQueueTimeouts: Long = 0L,
        localDrops: Long = 0L,
        txKbps: Double = 0.0,
        encOk: Long = 0L,
        net: NetFeedbackSample = NetFeedbackSample(),
    ): Int? {
        val localCongested = localQueueWaitMs > LOCAL_WAIT_CONGESTED_MS ||
            localQueueTimeouts > 0L ||
            localDrops > 0L

        val netCongested = net.congested ||
            net.droppedDelta > 0L ||
            net.videoQueueLen >= NET_QUEUE_CONGESTED_LEN ||
            net.writeMs >= NET_WRITE_CONGESTED_MS ||
            net.rttMs >= NET_RTT_CONGESTED_MS

        if (localCongested || netCongested) {
            cleanSecs = 0
            congestedStreak += 1
            if (congestedStreak < DOWN_STREAK_REQUIRED) {
                return null
            }
            if (elapsedSince(nowMs, lastChangeMs) < COOLDOWN_MS) {
                return null
            }

            val floorBps = min(MIN_BITRATE_BPS, userMaxBitrateBps)
            val stepped = ((currentBitrateBps.toLong() * 3L) / 4L).toInt()
            val next = if (txKbps < OBSERVED_TX_FLOOR_KBPS) {
                stepped.coerceIn(floorBps, userMaxBitrateBps)
            } else {
                val observedBps = (txKbps * 850.0)
                    .coerceIn(0.0, Int.MAX_VALUE.toDouble())
                    .toInt()
                min(observedBps, stepped).coerceIn(floorBps, userMaxBitrateBps)
            }

            if (next.toLong() + (currentBitrateBps / 12).toLong() < currentBitrateBps.toLong()) {
                currentBitrateBps = next
                lastChangeMs = nowMs
                lastDownMs = nowMs
                congestedStreak = 0
                return next
            }
            return null
        }

        // Only a non-congested sample resets the consecutive congestion streak.
        congestedStreak = 0

        val clean = localQueueWaitMs == 0L && localQueueTimeouts == 0L && localDrops == 0L
        if (clean) {
            if (elapsedSince(nowMs, lastChangeMs) < COOLDOWN_MS) {
                return null
            }
            if (currentBitrateBps < userMaxBitrateBps) {
                val downAt = lastDownMs
                if (downAt != null && elapsedSince(nowMs, downAt) < UP_HOLD_MS) {
                    return null
                }
                if (txKbps * 1000.0 > currentBitrateBps.toDouble() * 1.5) {
                    return null
                }
                cleanSecs += 1
                val requiredClean = if (encOk >= ACTIVE_MOTION_FPS_THRESHOLD) 3 else 6
                if (cleanSecs >= requiredClean) {
                    var next = min(
                        (currentBitrateBps.toLong() * 115L) / 100L,
                        userMaxBitrateBps.toLong(),
                    ).toInt()
                    if (next == currentBitrateBps) {
                        next = userMaxBitrateBps
                    }
                    currentBitrateBps = next
                    cleanSecs = 0
                    lastChangeMs = nowMs
                    return next
                }
            }
        } else if (localQueueWaitMs > 0L) {
            cleanSecs = 0
        }

        return null
    }

    private fun elapsedSince(nowMs: Long, earlierMs: Long): Long =
        (nowMs - earlierMs).coerceAtLeast(0L)

    companion object {
        const val MIN_BITRATE_BPS = 400_000
        const val COOLDOWN_MS = 3_000L
        const val DOWN_STREAK_REQUIRED = 2
        const val UP_HOLD_MS = 10_000L

        const val LOCAL_WAIT_CONGESTED_MS = 150L
        const val NET_QUEUE_CONGESTED_LEN = 3
        const val NET_WRITE_CONGESTED_MS = 80.0
        const val NET_RTT_CONGESTED_MS = 250.0
        const val OBSERVED_TX_FLOOR_KBPS = 400.0
        const val ACTIVE_MOTION_FPS_THRESHOLD = 10L

        /**
         * Initial quality cap applied once when a session connects over `transport == "relay"`.
         * Matches `NyaDesk/host/src/daemon.rs`.
         */
        const val RELAY_INITIAL_FPS = 30
        const val RELAY_INITIAL_BITRATE_KBPS = 1200
        const val RELAY_INITIAL_RESOLUTION = "720p"
    }
}
