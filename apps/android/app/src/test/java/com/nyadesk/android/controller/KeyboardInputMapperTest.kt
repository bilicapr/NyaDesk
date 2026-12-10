package com.nyadesk.android.controller

import android.view.KeyEvent
import com.nyadesk.android.core.HidKeyMap
import com.nyadesk.android.core.InputEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class KeyboardInputMapperTest {

    @Test
    fun mapsCoreAndroidKeyCodesToUsbHidUsagePage07() {
        val mapper = KeyboardInputMapper()

        // Letters
        assertEquals(HidKeyMap.HID_A, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_A))
        assertEquals(HidKeyMap.HID_Z, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_Z))

        // Digits
        assertEquals(HidKeyMap.HID_1, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_1))
        assertEquals(HidKeyMap.HID_0, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_0))

        // Function keys F1..F12
        assertEquals(HidKeyMap.HID_F1, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_F1))
        assertEquals(HidKeyMap.HID_F12, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_F12))

        // Modifiers L/R Ctrl, Shift, Alt, Meta
        assertEquals(HidKeyMap.HID_LEFT_CTRL, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_CTRL_LEFT))
        assertEquals(HidKeyMap.HID_RIGHT_CTRL, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_CTRL_RIGHT))
        assertEquals(HidKeyMap.HID_LEFT_SHIFT, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_SHIFT_LEFT))
        assertEquals(HidKeyMap.HID_RIGHT_SHIFT, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_SHIFT_RIGHT))
        assertEquals(HidKeyMap.HID_LEFT_ALT, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_ALT_LEFT))
        assertEquals(HidKeyMap.HID_RIGHT_ALT, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_ALT_RIGHT))
        assertEquals(HidKeyMap.HID_LEFT_META, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_META_LEFT))
        assertEquals(HidKeyMap.HID_RIGHT_META, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_META_RIGHT))

        // Navigation & editing
        assertEquals(HidKeyMap.HID_UP, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_DPAD_UP))
        assertEquals(HidKeyMap.HID_DOWN, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_DPAD_DOWN))
        assertEquals(HidKeyMap.HID_LEFT, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_DPAD_LEFT))
        assertEquals(HidKeyMap.HID_RIGHT, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_DPAD_RIGHT))
        assertEquals(HidKeyMap.HID_HOME, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_MOVE_HOME))
        assertEquals(HidKeyMap.HID_END, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_MOVE_END))
        assertEquals(HidKeyMap.HID_PAGE_UP, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_PAGE_UP))
        assertEquals(HidKeyMap.HID_PAGE_DOWN, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_PAGE_DOWN))
        assertEquals(HidKeyMap.HID_ENTER, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_ENTER))
        assertEquals(HidKeyMap.HID_TAB, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_TAB))
        assertEquals(HidKeyMap.HID_ESC, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_ESCAPE))
        assertEquals(HidKeyMap.HID_BACKSPACE, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_DEL))
        assertEquals(HidKeyMap.HID_DELETE, mapper.mapAndroidKeyCodeToHid(KeyEvent.KEYCODE_FORWARD_DEL))
    }

    @Test
    fun tracksPressedKeysAndMouseButtonsAndReleasesAllCleanly() {
        val mapper = KeyboardInputMapper()
        val emitted = mutableListOf<InputEvent>()

        mapper.emitKey(HidKeyMap.HID_LEFT_CTRL, down = true) { emitted.add(it) }
        mapper.emitKey(HidKeyMap.HID_C, down = true) { emitted.add(it) }
        mapper.emitMouseButton(InputEvent.BUTTON_LEFT, down = true) { emitted.add(it) }
        mapper.emitMouseButton(InputEvent.BUTTON_RIGHT, down = true) { emitted.add(it) }

        assertEquals(2, mapper.heldKeyCount())
        assertEquals(2, mapper.heldMouseButtonCount())

        // Release one button manually
        mapper.emitMouseButton(InputEvent.BUTTON_RIGHT, down = false) { emitted.add(it) }
        assertEquals(1, mapper.heldMouseButtonCount())

        val released = mutableListOf<InputEvent>()
        mapper.releaseAll { released.add(it) }

        assertEquals(0, mapper.heldKeyCount())
        assertEquals(0, mapper.heldMouseButtonCount())
        assertEquals(
            listOf(
                InputEvent.MouseButton(InputEvent.BUTTON_LEFT, down = false),
                InputEvent.Key(HidKeyMap.HID_C, down = false),
                InputEvent.Key(HidKeyMap.HID_LEFT_CTRL, down = false),
            ),
            released,
        )

        // Second releaseAll is a no-op
        val second = mapper.drainReleaseEvents()
        assertTrue(second.isEmpty())
    }

    @Test
    fun comboOrderingMovesModifiersFirstAndDropsDuplicates() {
        assertEquals(
            listOf(HidKeyMap.HID_LEFT_CTRL, HidKeyMap.HID_LEFT_SHIFT, HidKeyMap.HID_C),
            KeyboardInputMapper.orderCombo(
                listOf(HidKeyMap.HID_C, HidKeyMap.HID_LEFT_SHIFT, HidKeyMap.HID_LEFT_CTRL, HidKeyMap.HID_C),
            ),
        )
        // Invalid codes are discarded and an empty result emits nothing.
        assertTrue(KeyboardInputMapper.orderCombo(listOf(0, -1)).isEmpty())
    }

    @Test
    fun emitsKeyComboInPressOrderAndReverseReleaseOrder() {
        val mapper = KeyboardInputMapper()
        val events = mutableListOf<InputEvent>()

        mapper.emitKeyCombo(KeyboardInputMapper.ShortcutCombos.CTRL_ALT_DEL) { events.add(it) }

        assertEquals(
            listOf(
                InputEvent.Key(HidKeyMap.HID_LEFT_CTRL, down = true),
                InputEvent.Key(HidKeyMap.HID_LEFT_ALT, down = true),
                InputEvent.Key(HidKeyMap.HID_DELETE, down = true),
                InputEvent.Key(HidKeyMap.HID_DELETE, down = false),
                InputEvent.Key(HidKeyMap.HID_LEFT_ALT, down = false),
                InputEvent.Key(HidKeyMap.HID_LEFT_CTRL, down = false),
            ),
            events,
        )
        assertEquals(0, mapper.heldKeyCount())
    }

    @Test
    fun emitsUtf8TextAsKeyTextEvent() {
        val mapper = KeyboardInputMapper()
        val events = mutableListOf<InputEvent>()

        mapper.emitText("你好 NyaDesk") { events.add(it) }
        mapper.emitText("") { events.add(it) }

        assertEquals(listOf(InputEvent.KeyText("你好 NyaDesk")), events)
    }
}
