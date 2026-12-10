package com.nyadesk.android.host

import com.nyadesk.android.core.NetFeedbackEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AbrControllerTest {

    @Test
    fun netFeedbackDeltaTrackerConvertsCumulativeDropsAndHandlesReset() {
        val tracker = NetFeedbackDeltaTracker()

        // No events yet -> empty sample
        assertEquals(NetFeedbackSample(), tracker.takeSample())

        tracker.onEvent(
            NetFeedbackEvent(
                sessionId = "42",
                rttMs = 15.5,
                writeMs = 2.0,
                videoQueueLen = 1,
                dropped = 3,
                congested = false,
            ),
        )
        val first = tracker.takeSample()
        assertEquals(3L, first.droppedDelta)
        assertEquals(15.5, first.rttMs, 1e-6)
        assertEquals(1L, first.seq)

        // Calling again without new event yields default sample
        assertEquals(NetFeedbackSample(), tracker.takeSample())

        // Cumulative increases from 3 -> 5 => delta 2
        tracker.onEvent(
            NetFeedbackEvent(
                sessionId = "42",
                rttMs = Double.NaN,
                writeMs = -5.0,
                videoQueueLen = 4,
                dropped = 5,
                congested = true,
            ),
        )
        val second = tracker.takeSample()
        assertEquals(2L, second.droppedDelta)
        assertEquals(0.0, second.rttMs, 1e-6)
        assertEquals(0.0, second.writeMs, 1e-6)
        assertTrue(second.congested)

        // Counter reset (dropped drops from 5 -> 1) never underflows
        tracker.onEvent(
            NetFeedbackEvent(
                sessionId = "42",
                dropped = 1,
            ),
        )
        assertEquals(1L, tracker.takeSample().droppedDelta)
    }

    @Test
    fun abrRequiresTwoConsecutiveCongestedSamplesBeforeSteppingDown() {
        val abr = AbrController(initialMaxBitrateBps = 8_000_000, nowMs = 0L)
        val congested = NetFeedbackSample(congested = true)

        // Single congested sample after cooldown does not trigger step-down
        assertNull(abr.evaluate(nowMs = 4_000L, txKbps = 6000.0, encOk = 30, net = congested))
        assertEquals(8_000_000, abr.currentBitrateBps)

        // Clean sample clears streak
        assertNull(abr.evaluate(nowMs = 5_000L, txKbps = 6000.0, encOk = 30, net = NetFeedbackSample()))

        // One more congested sample starts streak at 1 again
        assertNull(abr.evaluate(nowMs = 6_000L, txKbps = 6000.0, encOk = 30, net = congested))

        // Second consecutive congested sample steps down to min(6000*850=5_100_000, 8M*0.75=6M) = 5_100_000
        val stepped = abr.evaluate(nowMs = 7_000L, txKbps = 6000.0, encOk = 30, net = congested)
        assertEquals(5_100_000, stepped)
        assertEquals(5_100_000, abr.currentBitrateBps)
    }

    @Test
    fun abrRespectsFloorAndUpHoldThenRecoversSmoothly() {
        val abr = AbrController(initialMaxBitrateBps = 1_000_000, nowMs = 0L)
        val highRtt = NetFeedbackSample(rttMs = 300.0)

        // Step down after 2 congested samples: 1_000_000 * 3 / 4 = 750_000
        assertNull(abr.evaluate(nowMs = 4_000L, txKbps = 200.0, encOk = 20, net = highRtt))
        val down1 = abr.evaluate(nowMs = 5_000L, txKbps = 200.0, encOk = 20, net = highRtt)
        assertEquals(750_000, down1)

        // During 10s up-hold (5_000..14_999), clean samples must NOT ramp up
        for (sec in 1..9) {
            assertNull(
                abr.evaluate(
                    nowMs = 5_000L + sec * 1_000L,
                    txKbps = 700.0,
                    encOk = 30,
                    net = NetFeedbackSample(),
                ),
            )
        }
        assertEquals(750_000, abr.currentBitrateBps)

        // After 10s hold, active motion (encOk >= 10) needs 3 clean seconds to step up x1.15
        assertNull(abr.evaluate(nowMs = 15_000L, txKbps = 700.0, encOk = 30))
        assertNull(abr.evaluate(nowMs = 16_000L, txKbps = 700.0, encOk = 30))
        val up1 = abr.evaluate(nowMs = 17_000L, txKbps = 700.0, encOk = 30)
        assertEquals(862_500, up1)
        assertEquals(862_500, abr.currentBitrateBps)
    }

    @Test
    fun abrClampsAtMinimumFloorAndSuppressesUpStepOnStaleHighWireRate() {
        val abr = AbrController(initialMaxBitrateBps = 500_000, nowMs = 0L)
        val netDrops = NetFeedbackSample(droppedDelta = 2)

        assertNull(abr.evaluate(nowMs = 4_000L, txKbps = 100.0, encOk = 15, net = netDrops))
        val floored = abr.evaluate(nowMs = 5_000L, txKbps = 100.0, encOk = 15, net = netDrops)
        assertNotNull(floored)
        assertEquals(AbrController.MIN_BITRATE_BPS, floored)

        // Wire still running > 1.5x target (700 kbps > 600 kbps) suppresses recovery
        for (i in 0..6) {
            assertNull(abr.evaluate(nowMs = 20_000L + i * 1_000L, txKbps = 700.0, encOk = 30))
        }
        assertEquals(AbrController.MIN_BITRATE_BPS, abr.currentBitrateBps)

        // Reset restores new user max cleanly
        abr.reset(4_000_000, nowMs = 30_000L)
        assertEquals(4_000_000, abr.currentBitrateBps)
        assertEquals(4_000_000, abr.userMaxBitrateBps)
        assertFalse(abr.currentBitrateBps < 4_000_000)
    }
}
