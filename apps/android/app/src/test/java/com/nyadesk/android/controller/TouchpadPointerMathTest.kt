package com.nyadesk.android.controller

import com.nyadesk.android.core.InputEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class TouchpadPointerMathTest {

    @Test
    fun relativePointerMovementAcceleratesFastFlicksAndClampsToUnitSquare() {
        val slow = TouchpadPointerMath.applyRelativeDelta(
            currentX = 0.5,
            currentY = 0.5,
            dxPx = 4f,
            dyPx = 0f,
            referenceWidthPx = 1000f,
            referenceHeightPx = 1000f,
            dtMs = 16L,
        )
        val fast = TouchpadPointerMath.applyRelativeDelta(
            currentX = 0.5,
            currentY = 0.5,
            dxPx = 40f,
            dyPx = 0f,
            referenceWidthPx = 1000f,
            referenceHeightPx = 1000f,
            dtMs = 16L,
        )

        val slowGain = (slow.x - 0.5) / 4.0
        val fastGain = (fast.x - 0.5) / 40.0
        assertTrue("Fast swipe should have higher acceleration gain than micro movement", fastGain > slowGain)

        // Clamping at boundaries [0.0, 1.0]
        val clampedHigh = TouchpadPointerMath.applyRelativeDelta(0.95, 0.95, 500f, 500f, 1000f, 1000f, 16L)
        assertEquals(1.0, clampedHigh.x, 1e-6)
        assertEquals(1.0, clampedHigh.y, 1e-6)

        val clampedLow = TouchpadPointerMath.applyRelativeDelta(0.05, 0.05, -500f, -500f, 1000f, 1000f, 16L)
        assertEquals(0.0, clampedLow.x, 1e-6)
        assertEquals(0.0, clampedLow.y, 1e-6)
    }

    @Test
    fun extractsAllFiveHardwareMouseButtons() {
        val mask = TouchpadPointerMath.BUTTON_MASK_PRIMARY or
            TouchpadPointerMath.BUTTON_MASK_SECONDARY or
            TouchpadPointerMath.BUTTON_MASK_TERTIARY or
            TouchpadPointerMath.BUTTON_MASK_BACK or
            TouchpadPointerMath.BUTTON_MASK_FORWARD

        assertEquals(
            setOf(
                InputEvent.BUTTON_LEFT,
                InputEvent.BUTTON_RIGHT,
                InputEvent.BUTTON_MIDDLE,
                InputEvent.BUTTON_BACK,
                InputEvent.BUTTON_FORWARD,
            ),
            TouchpadPointerMath.extractPressedButtons(mask),
        )
        assertTrue(TouchpadPointerMath.extractPressedButtons(0).isEmpty())
    }

    @Test
    fun wheelAccumulatorPreservesFractionalScrollAcrossEvents() {
        val acc = TouchpadPointerMath.WheelAccumulator(pixelsPerStep = 30f)

        assertEquals(0 to 0, acc.accumulate(10f, -15f))
        assertEquals(0 to -1, acc.accumulate(15f, -20f)) // accumX=25, accumY=-35 -> -1 step, rem -5
        assertEquals(1 to 0, acc.accumulate(10f, -5f))   // accumX=35 -> +1 step, rem 5; accumY=-10
    }
}
