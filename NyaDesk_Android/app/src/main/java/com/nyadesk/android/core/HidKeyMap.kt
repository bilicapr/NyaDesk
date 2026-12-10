package com.nyadesk.android.core

import android.view.KeyEvent

/**
 * Bidirectional mapping between Android [KeyEvent] keyCodes and USB HID Usage Codes
 * (Keyboard/Keypad Page 0x07), as required by NyaDesk Protocol v0.2 §2.2.
 */
object HidKeyMap {
    // Letters (0x04 - 0x1D)
    const val HID_A = 0x04
    const val HID_B = 0x05
    const val HID_C = 0x06
    const val HID_D = 0x07
    const val HID_E = 0x08
    const val HID_F = 0x09
    const val HID_G = 0x0A
    const val HID_H = 0x0B
    const val HID_I = 0x0C
    const val HID_J = 0x0D
    const val HID_K = 0x0E
    const val HID_L = 0x0F
    const val HID_M = 0x10
    const val HID_N = 0x11
    const val HID_O = 0x12
    const val HID_P = 0x13
    const val HID_Q = 0x14
    const val HID_R = 0x15
    const val HID_S = 0x16
    const val HID_T = 0x17
    const val HID_U = 0x18
    const val HID_V = 0x19
    const val HID_W = 0x1A
    const val HID_X = 0x1B
    const val HID_Y = 0x1C
    const val HID_Z = 0x1D

    // Number row (0x1E - 0x27)
    const val HID_1 = 0x1E
    const val HID_2 = 0x1F
    const val HID_3 = 0x20
    const val HID_4 = 0x21
    const val HID_5 = 0x22
    const val HID_6 = 0x23
    const val HID_7 = 0x24
    const val HID_8 = 0x25
    const val HID_9 = 0x26
    const val HID_0 = 0x27

    // Control & whitespace
    const val HID_ENTER = 0x28
    const val HID_ESC = 0x29
    const val HID_BACKSPACE = 0x2A
    const val HID_TAB = 0x2B
    const val HID_SPACE = 0x2C

    // Punctuation
    const val HID_MINUS = 0x2D
    const val HID_EQUAL = 0x2E
    const val HID_LEFT_BRACE = 0x2F
    const val HID_RIGHT_BRACE = 0x30
    const val HID_BACKSLASH = 0x31
    const val HID_SEMICOLON = 0x33
    const val HID_APOSTROPHE = 0x34
    const val HID_GRAVE = 0x35
    const val HID_COMMA = 0x36
    const val HID_DOT = 0x37
    const val HID_SLASH = 0x38
    const val HID_CAPS_LOCK = 0x39

    // Function keys (0x3A - 0x45)
    const val HID_F1 = 0x3A
    const val HID_F2 = 0x3B
    const val HID_F3 = 0x3C
    const val HID_F4 = 0x3D
    const val HID_F5 = 0x3E
    const val HID_F6 = 0x3F
    const val HID_F7 = 0x40
    const val HID_F8 = 0x41
    const val HID_F9 = 0x42
    const val HID_F10 = 0x43
    const val HID_F11 = 0x44
    const val HID_F12 = 0x45

    // System & navigation
    const val HID_PRINT_SCREEN = 0x46
    const val HID_SCROLL_LOCK = 0x47
    const val HID_PAUSE = 0x48
    const val HID_INSERT = 0x49
    const val HID_HOME = 0x4A
    const val HID_PAGE_UP = 0x4B
    const val HID_DELETE = 0x4C
    const val HID_END = 0x4D
    const val HID_PAGE_DOWN = 0x4E
    const val HID_RIGHT = 0x4F
    const val HID_LEFT = 0x50
    const val HID_DOWN = 0x51
    const val HID_UP = 0x52

    // Numpad
    const val HID_NUM_LOCK = 0x53
    const val HID_KP_DIVIDE = 0x54
    const val HID_KP_MULTIPLY = 0x55
    const val HID_KP_SUBTRACT = 0x56
    const val HID_KP_ADD = 0x57
    const val HID_KP_ENTER = 0x58
    const val HID_KP_1 = 0x59
    const val HID_KP_2 = 0x5A
    const val HID_KP_3 = 0x5B
    const val HID_KP_4 = 0x5C
    const val HID_KP_5 = 0x5D
    const val HID_KP_6 = 0x5E
    const val HID_KP_7 = 0x5F
    const val HID_KP_8 = 0x60
    const val HID_KP_9 = 0x61
    const val HID_KP_0 = 0x62
    const val HID_KP_DOT = 0x63
    const val HID_APPLICATION = 0x65

    // Modifiers (0xE0 - 0xE7)
    const val HID_LEFT_CTRL = 0xE0
    const val HID_LEFT_SHIFT = 0xE1
    const val HID_LEFT_ALT = 0xE2
    const val HID_LEFT_META = 0xE3
    const val HID_RIGHT_CTRL = 0xE4
    const val HID_RIGHT_SHIFT = 0xE5
    const val HID_RIGHT_ALT = 0xE6
    const val HID_RIGHT_META = 0xE7

    private val androidToHidMap: Map<Int, Int> = mapOf(
        // Letters
        KeyEvent.KEYCODE_A to HID_A,
        KeyEvent.KEYCODE_B to HID_B,
        KeyEvent.KEYCODE_C to HID_C,
        KeyEvent.KEYCODE_D to HID_D,
        KeyEvent.KEYCODE_E to HID_E,
        KeyEvent.KEYCODE_F to HID_F,
        KeyEvent.KEYCODE_G to HID_G,
        KeyEvent.KEYCODE_H to HID_H,
        KeyEvent.KEYCODE_I to HID_I,
        KeyEvent.KEYCODE_J to HID_J,
        KeyEvent.KEYCODE_K to HID_K,
        KeyEvent.KEYCODE_L to HID_L,
        KeyEvent.KEYCODE_M to HID_M,
        KeyEvent.KEYCODE_N to HID_N,
        KeyEvent.KEYCODE_O to HID_O,
        KeyEvent.KEYCODE_P to HID_P,
        KeyEvent.KEYCODE_Q to HID_Q,
        KeyEvent.KEYCODE_R to HID_R,
        KeyEvent.KEYCODE_S to HID_S,
        KeyEvent.KEYCODE_T to HID_T,
        KeyEvent.KEYCODE_U to HID_U,
        KeyEvent.KEYCODE_V to HID_V,
        KeyEvent.KEYCODE_W to HID_W,
        KeyEvent.KEYCODE_X to HID_X,
        KeyEvent.KEYCODE_Y to HID_Y,
        KeyEvent.KEYCODE_Z to HID_Z,

        // Number row
        KeyEvent.KEYCODE_1 to HID_1,
        KeyEvent.KEYCODE_2 to HID_2,
        KeyEvent.KEYCODE_3 to HID_3,
        KeyEvent.KEYCODE_4 to HID_4,
        KeyEvent.KEYCODE_5 to HID_5,
        KeyEvent.KEYCODE_6 to HID_6,
        KeyEvent.KEYCODE_7 to HID_7,
        KeyEvent.KEYCODE_8 to HID_8,
        KeyEvent.KEYCODE_9 to HID_9,
        KeyEvent.KEYCODE_0 to HID_0,

        // Control & whitespace
        KeyEvent.KEYCODE_ENTER to HID_ENTER,
        KeyEvent.KEYCODE_ESCAPE to HID_ESC,
        KeyEvent.KEYCODE_DEL to HID_BACKSPACE,
        KeyEvent.KEYCODE_TAB to HID_TAB,
        KeyEvent.KEYCODE_SPACE to HID_SPACE,

        // Punctuation
        KeyEvent.KEYCODE_MINUS to HID_MINUS,
        KeyEvent.KEYCODE_EQUALS to HID_EQUAL,
        KeyEvent.KEYCODE_LEFT_BRACKET to HID_LEFT_BRACE,
        KeyEvent.KEYCODE_RIGHT_BRACKET to HID_RIGHT_BRACE,
        KeyEvent.KEYCODE_BACKSLASH to HID_BACKSLASH,
        KeyEvent.KEYCODE_SEMICOLON to HID_SEMICOLON,
        KeyEvent.KEYCODE_APOSTROPHE to HID_APOSTROPHE,
        KeyEvent.KEYCODE_GRAVE to HID_GRAVE,
        KeyEvent.KEYCODE_COMMA to HID_COMMA,
        KeyEvent.KEYCODE_PERIOD to HID_DOT,
        KeyEvent.KEYCODE_SLASH to HID_SLASH,
        KeyEvent.KEYCODE_CAPS_LOCK to HID_CAPS_LOCK,

        // Function keys
        KeyEvent.KEYCODE_F1 to HID_F1,
        KeyEvent.KEYCODE_F2 to HID_F2,
        KeyEvent.KEYCODE_F3 to HID_F3,
        KeyEvent.KEYCODE_F4 to HID_F4,
        KeyEvent.KEYCODE_F5 to HID_F5,
        KeyEvent.KEYCODE_F6 to HID_F6,
        KeyEvent.KEYCODE_F7 to HID_F7,
        KeyEvent.KEYCODE_F8 to HID_F8,
        KeyEvent.KEYCODE_F9 to HID_F9,
        KeyEvent.KEYCODE_F10 to HID_F10,
        KeyEvent.KEYCODE_F11 to HID_F11,
        KeyEvent.KEYCODE_F12 to HID_F12,

        // System & navigation
        KeyEvent.KEYCODE_SYSRQ to HID_PRINT_SCREEN,
        KeyEvent.KEYCODE_SCROLL_LOCK to HID_SCROLL_LOCK,
        KeyEvent.KEYCODE_BREAK to HID_PAUSE,
        KeyEvent.KEYCODE_INSERT to HID_INSERT,
        KeyEvent.KEYCODE_MOVE_HOME to HID_HOME,
        KeyEvent.KEYCODE_PAGE_UP to HID_PAGE_UP,
        KeyEvent.KEYCODE_FORWARD_DEL to HID_DELETE,
        KeyEvent.KEYCODE_MOVE_END to HID_END,
        KeyEvent.KEYCODE_PAGE_DOWN to HID_PAGE_DOWN,
        KeyEvent.KEYCODE_DPAD_RIGHT to HID_RIGHT,
        KeyEvent.KEYCODE_DPAD_LEFT to HID_LEFT,
        KeyEvent.KEYCODE_DPAD_DOWN to HID_DOWN,
        KeyEvent.KEYCODE_DPAD_UP to HID_UP,

        // Numpad
        KeyEvent.KEYCODE_NUM_LOCK to HID_NUM_LOCK,
        KeyEvent.KEYCODE_NUMPAD_DIVIDE to HID_KP_DIVIDE,
        KeyEvent.KEYCODE_NUMPAD_MULTIPLY to HID_KP_MULTIPLY,
        KeyEvent.KEYCODE_NUMPAD_SUBTRACT to HID_KP_SUBTRACT,
        KeyEvent.KEYCODE_NUMPAD_ADD to HID_KP_ADD,
        KeyEvent.KEYCODE_NUMPAD_ENTER to HID_KP_ENTER,
        KeyEvent.KEYCODE_NUMPAD_1 to HID_KP_1,
        KeyEvent.KEYCODE_NUMPAD_2 to HID_KP_2,
        KeyEvent.KEYCODE_NUMPAD_3 to HID_KP_3,
        KeyEvent.KEYCODE_NUMPAD_4 to HID_KP_4,
        KeyEvent.KEYCODE_NUMPAD_5 to HID_KP_5,
        KeyEvent.KEYCODE_NUMPAD_6 to HID_KP_6,
        KeyEvent.KEYCODE_NUMPAD_7 to HID_KP_7,
        KeyEvent.KEYCODE_NUMPAD_8 to HID_KP_8,
        KeyEvent.KEYCODE_NUMPAD_9 to HID_KP_9,
        KeyEvent.KEYCODE_NUMPAD_0 to HID_KP_0,
        KeyEvent.KEYCODE_NUMPAD_DOT to HID_KP_DOT,
        KeyEvent.KEYCODE_MENU to HID_APPLICATION,

        // Modifiers
        KeyEvent.KEYCODE_CTRL_LEFT to HID_LEFT_CTRL,
        KeyEvent.KEYCODE_SHIFT_LEFT to HID_LEFT_SHIFT,
        KeyEvent.KEYCODE_ALT_LEFT to HID_LEFT_ALT,
        KeyEvent.KEYCODE_META_LEFT to HID_LEFT_META,
        KeyEvent.KEYCODE_CTRL_RIGHT to HID_RIGHT_CTRL,
        KeyEvent.KEYCODE_SHIFT_RIGHT to HID_RIGHT_SHIFT,
        KeyEvent.KEYCODE_ALT_RIGHT to HID_RIGHT_ALT,
        KeyEvent.KEYCODE_META_RIGHT to HID_RIGHT_META,
    )

    private val hidToAndroidMap: Map<Int, Int> =
        androidToHidMap.entries.associate { (androidCode, hidCode) -> hidCode to androidCode }

    fun androidKeyCodeToHid(keyCode: Int): Int? = androidToHidMap[keyCode]

    fun hidToAndroidKeyCode(hidCode: Int): Int? = hidToAndroidMap[hidCode]

    fun isModifier(hidCode: Int): Boolean = hidCode in HID_LEFT_CTRL..HID_RIGHT_META

    fun isShift(hidCode: Int): Boolean = hidCode == HID_LEFT_SHIFT || hidCode == HID_RIGHT_SHIFT

    /**
     * Converts a US-QWERTY USB HID Usage Code to a printable ASCII character for host-side
     * AccessibilityNodeInfo text fallback when direct key injection is unavailable.
     */
    fun hidToPrintableChar(hidCode: Int, shift: Boolean = false): Char? {
        if (hidCode in HID_A..HID_Z) {
            val base = ('a'.code + (hidCode - HID_A)).toChar()
            return if (shift) base.uppercaseChar() else base
        }
        return when (hidCode) {
            HID_1 -> if (shift) '!' else '1'
            HID_2 -> if (shift) '@' else '2'
            HID_3 -> if (shift) '#' else '3'
            HID_4 -> if (shift) '$' else '4'
            HID_5 -> if (shift) '%' else '5'
            HID_6 -> if (shift) '^' else '6'
            HID_7 -> if (shift) '&' else '7'
            HID_8 -> if (shift) '*' else '8'
            HID_9 -> if (shift) '(' else '9'
            HID_0 -> if (shift) ')' else '0'
            HID_SPACE -> ' '
            HID_MINUS -> if (shift) '_' else '-'
            HID_EQUAL -> if (shift) '+' else '='
            HID_LEFT_BRACE -> if (shift) '{' else '['
            HID_RIGHT_BRACE -> if (shift) '}' else ']'
            HID_BACKSLASH -> if (shift) '|' else '\\'
            HID_SEMICOLON -> if (shift) ':' else ';'
            HID_APOSTROPHE -> if (shift) '"' else '\''
            HID_GRAVE -> if (shift) '~' else '`'
            HID_COMMA -> if (shift) '<' else ','
            HID_DOT -> if (shift) '>' else '.'
            HID_SLASH -> if (shift) '?' else '/'
            HID_KP_DIVIDE -> '/'
            HID_KP_MULTIPLY -> '*'
            HID_KP_SUBTRACT -> '-'
            HID_KP_ADD -> '+'
            HID_KP_1 -> '1'
            HID_KP_2 -> '2'
            HID_KP_3 -> '3'
            HID_KP_4 -> '4'
            HID_KP_5 -> '5'
            HID_KP_6 -> '6'
            HID_KP_7 -> '7'
            HID_KP_8 -> '8'
            HID_KP_9 -> '9'
            HID_KP_0 -> '0'
            HID_KP_DOT -> '.'
            else -> null
        }
    }
}
