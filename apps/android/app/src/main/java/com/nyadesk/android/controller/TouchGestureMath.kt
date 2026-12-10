package com.nyadesk.android.controller

import kotlin.math.abs
import kotlin.math.hypot

/**
 * Pure gesture math shared by [TouchInputController] and the floating mouse bar.
 * No Android types, so JVM unit tests can exercise it directly.
 */
object TouchGestureMath {

    enum class ScrollAxis { NONE, HORIZONTAL, VERTICAL }

    data class ScrollDelta(val stepsX: Int, val stepsY: Int) {
        val hasSteps: Boolean get() = stepsX != 0 || stepsY != 0
    }

    /**
     * Two-finger wheel resolver. The first axis whose raw travel passes [axisLockPx]
     * wins for the rest of the gesture, so a wobbly diagonal swipe cannot alternate
     * between horizontal and vertical wheel events. Displacement along the locked
     * axis is converted into whole steps of [pixelsPerStep]; the remainder carries
     * into the next event (and into inertia after the fingers lift).
     */
    class ScrollAxisAccumulator(
        private val pixelsPerStep: Float = 10f,
        private val axisLockPx: Float = 8f,
    ) {
        var axis: ScrollAxis = ScrollAxis.NONE
            private set

        private var rawX = 0f
        private var rawY = 0f
        private var remainder = 0f

        private val stepPx: Float get() = pixelsPerStep.coerceAtLeast(1f)

        fun reset() {
            axis = ScrollAxis.NONE
            rawX = 0f
            rawY = 0f
            remainder = 0f
        }

        fun accumulate(dxPx: Float, dyPx: Float): ScrollDelta {
            if (!dxPx.isFinite() || !dyPx.isFinite()) return ScrollDelta(0, 0)

            if (axis == ScrollAxis.NONE) {
                rawX += dxPx
                rawY += dyPx
                val lock = axisLockPx.coerceAtLeast(1f)
                if (abs(rawX) < lock && abs(rawY) < lock) return ScrollDelta(0, 0)
                axis = if (abs(rawX) >= abs(rawY)) ScrollAxis.HORIZONTAL else ScrollAxis.VERTICAL
                // Keep the pre-lock travel so the first notch is not swallowed.
                remainder = if (axis == ScrollAxis.HORIZONTAL) rawX else rawY
            } else {
                remainder += if (axis == ScrollAxis.HORIZONTAL) dxPx else dyPx
            }

            val steps = (remainder / stepPx).toInt()
            remainder -= steps * stepPx
            return when (axis) {
                ScrollAxis.HORIZONTAL -> ScrollDelta(stepsX = steps, stepsY = 0)
                ScrollAxis.VERTICAL -> ScrollDelta(stepsX = 0, stepsY = steps)
                ScrollAxis.NONE -> ScrollDelta(0, 0)
            }
        }
    }

    /**
     * Counts rapid successive taps that stay within [slopPx]. A slow or distant tap
     * restarts the sequence at 1. [anchorX]/[anchorY] remember the first tap of the
     * sequence so repeat clicks (double-clicks) keep landing on the same spot.
     */
    class TapSequence(
        private val timeoutMs: Long = 280L,
        private val slopPx: Float = 48f,
    ) {
        var count: Int = 0
            private set
        var anchorX: Float = 0f
            private set
        var anchorY: Float = 0f
            private set

        private var lastTimeMs = 0L
        private var lastX = 0f
        private var lastY = 0f

        fun register(nowMs: Long, x: Float, y: Float): Int {
            val withinTimeout = nowMs - lastTimeMs in 0..timeoutMs
            val nearLast = hypot((x - lastX).toDouble(), (y - lastY).toDouble()) <= slopPx
            if (count == 0 || !withinTimeout || !nearLast) {
                count = 0
                anchorX = x
                anchorY = y
            }
            count += 1
            lastTimeMs = nowMs
            lastX = x
            lastY = y
            return count
        }

        fun reset() {
            count = 0
            lastTimeMs = 0L
        }
    }

    /**
     * Mouse-bar wheel accumulator: 10dp of vertical travel is one notch.
     * [maxStepsPerEvent] caps a single event; the leftover stays queued so a
     * finger that keeps dragging (even outside the widget) continues scrolling.
     */
    class WheelStepAccumulator(
        private val pixelsPerStep: Float = 10f,
        private val maxStepsPerEvent: Int = 8,
    ) {
        private var remainder = 0f

        fun reset() {
            remainder = 0f
        }

        /** Positive [deltaPx] (finger moving up) scrolls up. */
        fun accumulate(deltaPx: Float): Int {
            if (!deltaPx.isFinite()) return 0
            val stepPx = pixelsPerStep.coerceAtLeast(1f)
            remainder += deltaPx
            val raw = (remainder / stepPx).toInt()
            val limit = maxStepsPerEvent.coerceAtLeast(1)
            val steps = raw.coerceIn(-limit, limit)
            remainder -= steps * stepPx
            return steps
        }
    }
}
