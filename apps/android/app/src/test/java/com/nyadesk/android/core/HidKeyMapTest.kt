package com.nyadesk.android.core

import android.view.KeyEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class HidKeyMapTest {

    @Test
    fun lettersMapToUsbHidUsagePage07() {
        assertEquals(0x04, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_A))
        assertEquals(0x1D, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_Z))
        assertEquals(KeyEvent.KEYCODE_A, HidKeyMap.hidToAndroidKeyCode(HidKeyMap.HID_A))
        assertEquals(KeyEvent.KEYCODE_Z, HidKeyMap.hidToAndroidKeyCode(HidKeyMap.HID_Z))
    }

    @Test
    fun digitsControlAndNavigationKeysMatchUsbHidSpec() {
        assertEquals(0x1E, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_1))
        assertEquals(0x27, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_0))
        assertEquals(0x28, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_ENTER))
        assertEquals(0x29, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_ESCAPE))
        // Android KEYCODE_DEL is Backspace; KEYCODE_FORWARD_DEL is Delete
        assertEquals(0x2A, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_DEL))
        assertEquals(0x4C, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_FORWARD_DEL))
        assertEquals(0x2B, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_TAB))
        assertEquals(0x2C, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_SPACE))
        assertEquals(0x3A, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_F1))
        assertEquals(0x45, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_F12))
        assertEquals(0x4F, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_DPAD_RIGHT))
        assertEquals(0x50, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_DPAD_LEFT))
        assertEquals(0x51, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_DPAD_DOWN))
        assertEquals(0x52, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_DPAD_UP))
    }

    @Test
    fun modifiersMapAndIdentifyCorrectly() {
        assertEquals(0xE0, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_CTRL_LEFT))
        assertEquals(0xE1, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_SHIFT_LEFT))
        assertEquals(0xE2, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_ALT_LEFT))
        assertEquals(0xE3, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_META_LEFT))
        assertEquals(0xE4, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_CTRL_RIGHT))
        assertEquals(0xE5, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_SHIFT_RIGHT))
        assertEquals(0xE6, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_ALT_RIGHT))
        assertEquals(0xE7, HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_META_RIGHT))

        assertTrue(HidKeyMap.isModifier(HidKeyMap.HID_LEFT_CTRL))
        assertTrue(HidKeyMap.isModifier(HidKeyMap.HID_RIGHT_META))
        assertFalse(HidKeyMap.isModifier(HidKeyMap.HID_A))
        assertTrue(HidKeyMap.isShift(HidKeyMap.HID_LEFT_SHIFT))
        assertTrue(HidKeyMap.isShift(HidKeyMap.HID_RIGHT_SHIFT))
        assertFalse(HidKeyMap.isShift(HidKeyMap.HID_LEFT_CTRL))
    }

    @Test
    fun printableCharConversionSupportsShift() {
        assertEquals('a', HidKeyMap.hidToPrintableChar(HidKeyMap.HID_A, shift = false))
        assertEquals('A', HidKeyMap.hidToPrintableChar(HidKeyMap.HID_A, shift = true))
        assertEquals('1', HidKeyMap.hidToPrintableChar(HidKeyMap.HID_1, shift = false))
        assertEquals('!', HidKeyMap.hidToPrintableChar(HidKeyMap.HID_1, shift = true))
        assertEquals('/', HidKeyMap.hidToPrintableChar(HidKeyMap.HID_SLASH, shift = false))
        assertEquals('?', HidKeyMap.hidToPrintableChar(HidKeyMap.HID_SLASH, shift = true))
        assertNull(HidKeyMap.hidToPrintableChar(HidKeyMap.HID_ESC, shift = false))
        assertNull(HidKeyMap.androidKeyCodeToHid(KeyEvent.KEYCODE_UNKNOWN))
    }
}
