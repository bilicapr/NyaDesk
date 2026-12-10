package com.nyadesk.android.controller

import org.junit.Assert.assertEquals
import org.junit.Test

class TouchGestureMathTest {

    @Test
    fun verticalScrollLocksAxisAndIgnoresCrossAxisJitter() {
        val acc = TouchGestureMath.ScrollAxisAccumulator(pixelsPerStep = 10f, axisLockPx = 8f)

        // Below the lock threshold nothing is emitted yet.
        assertEquals(TouchGestureMath.ScrollDelta(0, 0), acc.accumulate(2f, 5f))
        assertEquals(TouchGestureMath.ScrollAxis.NONE, acc.axis)

        // dy dominates -> vertical lock, pre-lock travel included: 11px -> 1 step, 1px rest.
        val lock = acc.accumulate(1f, 6f)
        assertEquals(TouchGestureMath.ScrollAxis.VERTICAL, acc.axis)
        assertEquals(0, lock.stepsX)
        assertEquals(1, lock.stepsY)

        // Horizontal wobble is discarded once the axis is locked.
        val wobble = acc.accumulate(40f, 3f)
        assertEquals(0, wobble.stepsX)
        assertEquals(0, wobble.stepsY) // 1px remainder + 3px < 10px step
    }

    @Test
    fun horizontalScrollEmitsDxStepsAndCarriesRemainder() {
        val acc = TouchGestureMath.ScrollAxisAccumulator(pixelsPerStep = 10f, axisLockPx = 8f)

        val first = acc.accumulate(14f, 2f)
        assertEquals(TouchGestureMath.ScrollAxis.HORIZONTAL, acc.axis)
        assertEquals(1, first.stepsX)
        assertEquals(0, first.stepsY)

        assertEquals(TouchGestureMath.ScrollDelta(0, 0), acc.accumulate(4f, 0f)) // 8px carried
        val third = acc.accumulate(3f, 0f) // 11px -> 1 step, 1px carried
        assertEquals(1, third.stepsX)
        assertEquals(0, third.stepsY)
    }

    @Test
    fun wheelRemainderSurvivesManySmallEvents() {
        val acc = TouchGestureMath.ScrollAxisAccumulator(pixelsPerStep = 10f, axisLockPx = 8f)

        assertEquals(TouchGestureMath.ScrollDelta(0, 0), acc.accumulate(0f, 4f))
        assertEquals(TouchGestureMath.ScrollDelta(0, 0), acc.accumulate(0f, 4f)) // locked at 8, no full step
        assertEquals(1, acc.accumulate(0f, 4f).stepsY) // 12px -> 1 step, 2px rest
        assertEquals(0, acc.accumulate(0f, 2f).stepsY) // 4px rest, still short of a step
    }

    @Test
    fun resetClearsAxisAndRemainder() {
        val acc = TouchGestureMath.ScrollAxisAccumulator(pixelsPerStep = 10f, axisLockPx = 8f)
        acc.accumulate(0f, 15f)
        assertEquals(TouchGestureMath.ScrollAxis.VERTICAL, acc.axis)

        acc.reset()
        assertEquals(TouchGestureMath.ScrollAxis.NONE, acc.axis)
        assertEquals(TouchGestureMath.ScrollDelta(0, 0), acc.accumulate(0f, 6f))
        assertEquals(TouchGestureMath.ScrollAxis.NONE, acc.axis)
    }

    @Test
    fun tapSequenceCountsOnlyRapidNearbyTapsAndKeepsFirstAnchor() {
        val taps = TouchGestureMath.TapSequence(timeoutMs = 300L, slopPx = 40f)

        assertEquals(1, taps.register(1_000L, 100f, 100f))
        assertEquals(2, taps.register(1_100L, 120f, 110f))
        assertEquals(100f, taps.anchorX, 1e-4f)
        assertEquals(100f, taps.anchorY, 1e-4f)
        assertEquals(3, taps.register(1_250L, 110f, 120f))

        // Timeout restarts the sequence at 1.
        assertEquals(1, taps.register(1_800L, 110f, 120f))
        // A distant tap also restarts.
        assertEquals(1, taps.register(1_850L, 300f, 300f))
        assertEquals(300f, taps.anchorX, 1e-4f)
    }

    @Test
    fun tapSequenceResetStartsClean() {
        val taps = TouchGestureMath.TapSequence(timeoutMs = 300L, slopPx = 40f)
        taps.register(1_000L, 10f, 10f)
        taps.register(1_050L, 10f, 10f)
        taps.reset()
        assertEquals(1, taps.register(1_100L, 10f, 10f))
    }

    @Test
    fun mouseBarWheelConvertsTenPxToNotchAndCarriesRemainder() {
        val wheel = TouchGestureMath.WheelStepAccumulator(pixelsPerStep = 10f, maxStepsPerEvent = 8)
        assertEquals(0, wheel.accumulate(4f))
        assertEquals(1, wheel.accumulate(7f)) // 11px -> 1 notch, 1px carried
        assertEquals(0, wheel.accumulate(-1f)) // cancels the 1px carry
        assertEquals(-1, wheel.accumulate(-10f))
    }

    @Test
    fun mouseBarWheelCapsPerEventButKeepsFlingRemainder() {
        val wheel = TouchGestureMath.WheelStepAccumulator(pixelsPerStep = 10f, maxStepsPerEvent = 8)
        assertEquals(8, wheel.accumulate(100f)) // capped, 20px queued
        assertEquals(2, wheel.accumulate(0f)) // fling continues without new movement
        wheel.reset()
        assertEquals(0, wheel.accumulate(0f))
    }
}
