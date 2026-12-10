package com.nyadesk.android.host

import com.nyadesk.android.core.HidKeyMap
import com.nyadesk.android.core.InputEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class InputGestureStateMachineTest {

    @Test
    fun leftButtonDistinguishesTapLongPressAndDrag() {
        val sm = InputGestureStateMachine(screenWidth = 1001, screenHeight = 2001)

        // Move to center -> (500, 1000)
        assertTrue(sm.onEvent(InputEvent.MouseMove(0.5, 0.5, 0), nowMs = 0L).isEmpty())
        assertEquals(500f, sm.pointerX, 0.01f)
        assertEquals(1000f, sm.pointerY, 0.01f)

        // Quick tap (< 450ms, no move)
        assertTrue(sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_LEFT, down = true), nowMs = 100L).isEmpty())
        val tapActions = sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_LEFT, down = false), nowMs = 180L)
        assertEquals(
            listOf(HostInputAction.Tap(500f, 1000f, InputGestureStateMachine.TAP_DURATION_MS)),
            tapActions,
        )

        // Long press (>= 450ms, tiny jitter below 12px slop)
        sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_LEFT, down = true), nowMs = 1000L)
        sm.onEvent(InputEvent.MouseMove(0.502, 0.501, 0), nowMs = 1200L)
        val longPress = sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_LEFT, down = false), nowMs = 1550L)
        assertEquals(1, longPress.size)
        assertTrue(longPress[0] is HostInputAction.LongPress)

        // Drag (>= 12px movement)
        sm.onEvent(InputEvent.MouseMove(0.2, 0.2, 0), nowMs = 2000L)
        sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_LEFT, down = true), nowMs = 2000L)
        sm.onEvent(InputEvent.MouseMove(0.8, 0.4, 0), nowMs = 2150L)
        val drag = sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_LEFT, down = false), nowMs = 2250L)
        assertEquals(
            listOf(HostInputAction.Drag(200f, 400f, 800f, 800f, 250L)),
            drag,
        )
    }

    @Test
    fun rightAndMiddleMouseButtonsMapToBackLongPressAndHome() {
        val sm = InputGestureStateMachine(1080, 1920)
        sm.onEvent(InputEvent.MouseMove(0.5, 0.5, 0), nowMs = 0L)

        // Quick right click -> BACK
        sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_RIGHT, true), nowMs = 10L)
        assertEquals(
            listOf(HostInputAction.GlobalAction(HostGlobalAction.BACK)),
            sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_RIGHT, false), nowMs = 100L),
        )

        // Held right click -> LongPress
        sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_RIGHT, true), nowMs = 200L)
        val rightLong = sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_RIGHT, false), nowMs = 750L)
        assertEquals(1, rightLong.size)
        assertTrue(rightLong[0] is HostInputAction.LongPress)

        // Middle click -> HOME
        sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_MIDDLE, true), nowMs = 800L)
        assertEquals(
            listOf(HostInputAction.GlobalAction(HostGlobalAction.HOME)),
            sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_MIDDLE, false), nowMs = 850L),
        )
    }

    @Test
    fun wheelAccumulatesFractionsAndEmitsDirectionalScrollSwipe() {
        val sm = InputGestureStateMachine(1080, 1920)
        sm.onEvent(InputEvent.MouseMove(0.5, 0.5, 0), nowMs = 0L)

        // First half-tick accumulates, emits nothing
        assertTrue(sm.onEvent(InputEvent.Wheel(0.0, -0.5), nowMs = 10L).isEmpty())
        // Second half-tick reaches -1.0 -> swipes upward (endY < startY)
        val actions = sm.onEvent(InputEvent.Wheel(0.0, -0.5), nowMs = 20L)
        assertEquals(1, actions.size)
        val swipe = actions[0] as HostInputAction.ScrollSwipe
        assertTrue(swipe.endY < swipe.startY)
    }

    @Test
    fun hidKeysModifiersShortcutsAndKeyTextMapCleanlyAndReleaseAllClearsState() {
        val sm = InputGestureStateMachine(1080, 1920)

        // Esc -> BACK
        assertEquals(
            listOf(HostInputAction.GlobalAction(HostGlobalAction.BACK)),
            sm.onEvent(InputEvent.Key(HidKeyMap.HID_ESC, true), nowMs = 1L),
        )
        sm.onEvent(InputEvent.Key(HidKeyMap.HID_ESC, false), nowMs = 2L)

        // Meta tap -> HOME on release
        assertTrue(sm.onEvent(InputEvent.Key(HidKeyMap.HID_LEFT_META, true), nowMs = 3L).isEmpty())
        assertEquals(
            listOf(HostInputAction.GlobalAction(HostGlobalAction.HOME)),
            sm.onEvent(InputEvent.Key(HidKeyMap.HID_LEFT_META, false), nowMs = 4L),
        )

        // Alt+Tab -> RECENTS
        sm.onEvent(InputEvent.Key(HidKeyMap.HID_LEFT_ALT, true), nowMs = 5L)
        assertEquals(
            listOf(HostInputAction.GlobalAction(HostGlobalAction.RECENTS)),
            sm.onEvent(InputEvent.Key(HidKeyMap.HID_TAB, true), nowMs = 6L),
        )
        sm.onEvent(InputEvent.Key(HidKeyMap.HID_TAB, false), nowMs = 7L)
        sm.onEvent(InputEvent.Key(HidKeyMap.HID_LEFT_ALT, false), nowMs = 8L)

        // Shift + 'a' -> "A", Ctrl+V -> PASTE
        sm.onEvent(InputEvent.Key(HidKeyMap.HID_LEFT_SHIFT, true), nowMs = 10L)
        assertEquals(
            listOf(HostInputAction.InsertText("A")),
            sm.onEvent(InputEvent.Key(HidKeyMap.HID_A, true), nowMs = 11L),
        )
        sm.onEvent(InputEvent.Key(HidKeyMap.HID_A, false), nowMs = 12L)
        sm.onEvent(InputEvent.Key(HidKeyMap.HID_LEFT_SHIFT, false), nowMs = 13L)

        sm.onEvent(InputEvent.Key(HidKeyMap.HID_LEFT_CTRL, true), nowMs = 14L)
        assertEquals(
            listOf(HostInputAction.EditKey(HostEditAction.PASTE)),
            sm.onEvent(InputEvent.Key(HidKeyMap.HID_V, true), nowMs = 15L),
        )

        // UTF-8 KeyText
        assertEquals(
            listOf(HostInputAction.InsertText("你好NyaDesk")),
            sm.onEvent(InputEvent.KeyText("你好NyaDesk"), nowMs = 16L),
        )

        // releaseAll clears held keys and buttons cleanly
        sm.onEvent(InputEvent.MouseButton(InputEvent.BUTTON_LEFT, true), nowMs = 17L)
        assertTrue(sm.activeHeldKeys.isNotEmpty())
        assertTrue(sm.activeHeldButtons.isNotEmpty())
        sm.releaseAll()
        assertTrue(sm.activeHeldKeys.isEmpty())
        assertTrue(sm.activeHeldButtons.isEmpty())
    }
}
