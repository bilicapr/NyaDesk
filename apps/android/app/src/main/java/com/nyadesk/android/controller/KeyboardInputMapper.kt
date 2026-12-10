package com.nyadesk.android.controller

import android.view.KeyEvent
import com.nyadesk.android.core.HidKeyMap
import com.nyadesk.android.core.InputEvent

/**
 * Maps Android [KeyEvent]s and virtual shortcuts to NyaDesk USB HID Usage Code (page 0x07)
 * [InputEvent.Key] / [InputEvent.KeyText] events, and tracks all currently held keys & mouse
 * buttons so [releaseAll] reliably releases them on disconnect, pause, focus loss, or permission revoke.
 */
class KeyboardInputMapper {

    private val lock = Any()
    private val pressedHidKeys = LinkedHashSet<Int>()
    private val pressedMouseButtons = LinkedHashSet<Int>()

    /**
     * Maps an Android [KeyEvent] keyCode to a USB HID Usage Code (Keyboard/Keypad page 0x07).
     * Delegates to shared [HidKeyMap] and handles extra numpad/hardware keycodes cleanly.
     */
    fun mapAndroidKeyCodeToHid(keyCode: Int): Int? {
        HidKeyMap.androidKeyCodeToHid(keyCode)?.let { return it }
        return when (keyCode) {
            KeyEvent.KEYCODE_NUMPAD_COMMA -> HidKeyMap.HID_COMMA
            KeyEvent.KEYCODE_NUMPAD_EQUALS -> HidKeyMap.HID_EQUAL
            KeyEvent.KEYCODE_NUMPAD_LEFT_PAREN -> HidKeyMap.HID_9
            KeyEvent.KEYCODE_NUMPAD_RIGHT_PAREN -> HidKeyMap.HID_0
            KeyEvent.KEYCODE_PLUS -> HidKeyMap.HID_KP_ADD
            KeyEvent.KEYCODE_STAR -> HidKeyMap.HID_KP_MULTIPLY
            else -> null
        }
    }

    /**
     * Converts an Android [KeyEvent] (hardware keyboard or soft keyboard key event) into zero or more
     * protocol [InputEvent]s and updates pressed-key tracking accordingly.
     *
     * Returns `true` if the event was translated and emitted.
     */
    fun handleAndroidKeyEvent(event: KeyEvent, emit: (InputEvent) -> Unit): Boolean {
        // Ignore system volume/power/camera keys so Android handles them locally.
        if (isLocalOnlySystemKey(event.keyCode)) return false

        @Suppress("DEPRECATION")
        if (event.action == KeyEvent.ACTION_MULTIPLE) {
            val chars = event.characters
            if (!chars.isNullOrEmpty()) {
                emit(InputEvent.KeyText(chars))
                return true
            }
            val hid = mapAndroidKeyCodeToHid(event.keyCode) ?: return false
            val repeats = event.repeatCount.coerceIn(1, 32)
            repeat(repeats) {
                emitKey(hid, down = true, emit = emit)
                emitKey(hid, down = false, emit = emit)
            }
            return true
        }

        val isDown = event.action == KeyEvent.ACTION_DOWN
        val isUp = event.action == KeyEvent.ACTION_UP
        if (!isDown && !isUp) return false

        val hid = mapAndroidKeyCodeToHid(event.keyCode)
        if (hid != null) {
            emitKey(hid, down = isDown, emit = emit)
            return true
        }

        // Fallback for non-US / symbol keys that don't have a direct Android keyCode -> HID entry
        // (e.g. KEYCODE_AT, KEYCODE_POUND, accented hardware keys).
        if (isDown) {
            val unicodeChar = event.unicodeChar
            if (unicodeChar > 0 && !Character.isISOControl(unicodeChar)) {
                emit(InputEvent.KeyText(String(Character.toChars(unicodeChar))))
                return true
            }
        }
        return false
    }

    /**
     * Records an outgoing [InputEvent] in pressed-state tracking so [releaseAll] stays accurate
     * even when events originate from [TouchInputController], virtual shortcut buttons, or UI calls.
     */
    fun recordOutgoingEvent(event: InputEvent) {
        synchronized(lock) {
            when (event) {
                is InputEvent.Key -> {
                    if (event.code > 0) {
                        if (event.down) pressedHidKeys.add(event.code) else pressedHidKeys.remove(event.code)
                    }
                }

                is InputEvent.MouseButton -> {
                    if (event.button > 0) {
                        if (event.down) pressedMouseButtons.add(event.button) else pressedMouseButtons.remove(event.button)
                    }
                }

                else -> Unit
            }
        }
    }

    fun emitKey(hidCode: Int, down: Boolean, emit: (InputEvent) -> Unit) {
        if (hidCode <= 0) return
        val ev = InputEvent.Key(code = hidCode, down = down)
        recordOutgoingEvent(ev)
        emit(ev)
    }

    fun emitMouseButton(button: Int, down: Boolean, emit: (InputEvent) -> Unit) {
        if (button <= 0) return
        val ev = InputEvent.MouseButton(button = button, down = down)
        recordOutgoingEvent(ev)
        emit(ev)
    }

    /**
     * Emits a UTF-8 IME commit string as [InputEvent.KeyText].
     */
    fun emitText(text: String, emit: (InputEvent) -> Unit) {
        if (text.isEmpty()) return
        emit(InputEvent.KeyText(text))
    }

    /**
     * Presses every HID code in [hidCodes] in order, then releases them in reverse order.
     * Modifiers are moved ahead of regular keys so the host sees Ctrl before C even when
     * a caller lists the combo in the user's tap order.
     */
    fun emitKeyCombo(hidCodes: List<Int>, emit: (InputEvent) -> Unit) {
        val ordered = orderCombo(hidCodes)
        if (ordered.isEmpty()) return
        for (code in ordered) {
            emitKey(code, down = true, emit = emit)
        }
        for (i in ordered.lastIndex downTo 0) {
            emitKey(ordered[i], down = false, emit = emit)
        }
    }

    /**
     * Drains all currently held mouse buttons and HID keys into release events (`down = false`).
     */
    fun drainReleaseEvents(): List<InputEvent> {
        val releases = ArrayList<InputEvent>()
        synchronized(lock) {
            for (btn in pressedMouseButtons) {
                releases.add(InputEvent.MouseButton(button = btn, down = false))
            }
            pressedMouseButtons.clear()

            // Release keys in reverse press order (regular keys before modifiers).
            val keys = pressedHidKeys.toList()
            pressedHidKeys.clear()
            for (i in keys.lastIndex downTo 0) {
                releases.add(InputEvent.Key(code = keys[i], down = false))
            }
        }
        return releases
    }

    /**
     * Releases all currently held mouse buttons and HID keys via [emit].
     */
    fun releaseAll(emit: (InputEvent) -> Unit) {
        for (ev in drainReleaseEvents()) {
            emit(ev)
        }
    }

    fun heldKeyCount(): Int = synchronized(lock) { pressedHidKeys.size }
    fun heldMouseButtonCount(): Int = synchronized(lock) { pressedMouseButtons.size }

    fun snapshotHeldKeys(): Set<Int> = synchronized(lock) { pressedHidKeys.toSet() }
    fun snapshotHeldMouseButtons(): Set<Int> = synchronized(lock) { pressedMouseButtons.toSet() }

    private fun isLocalOnlySystemKey(keyCode: Int): Boolean = when (keyCode) {
        KeyEvent.KEYCODE_VOLUME_UP,
        KeyEvent.KEYCODE_VOLUME_DOWN,
        KeyEvent.KEYCODE_VOLUME_MUTE,
        KeyEvent.KEYCODE_POWER,
        KeyEvent.KEYCODE_HOME,
        KeyEvent.KEYCODE_APP_SWITCH,
        KeyEvent.KEYCODE_BACK,
        KeyEvent.KEYCODE_CAMERA,
        KeyEvent.KEYCODE_HEADSETHOOK -> true
        else -> false
    }

    /**
     * Common desktop shortcut combinations (USB HID Page 0x07).
     */
    object ShortcutCombos {
        val CTRL_C = listOf(HidKeyMap.HID_LEFT_CTRL, HidKeyMap.HID_C)
        val CTRL_V = listOf(HidKeyMap.HID_LEFT_CTRL, HidKeyMap.HID_V)
        val CTRL_X = listOf(HidKeyMap.HID_LEFT_CTRL, HidKeyMap.HID_X)
        val CTRL_Z = listOf(HidKeyMap.HID_LEFT_CTRL, HidKeyMap.HID_Z)
        val CTRL_A = listOf(HidKeyMap.HID_LEFT_CTRL, HidKeyMap.HID_A)
        val ALT_TAB = listOf(HidKeyMap.HID_LEFT_ALT, HidKeyMap.HID_TAB)
        val ALT_F4 = listOf(HidKeyMap.HID_LEFT_ALT, HidKeyMap.HID_F4)
        val WIN = listOf(HidKeyMap.HID_LEFT_META)
        val WIN_D = listOf(HidKeyMap.HID_LEFT_META, HidKeyMap.HID_D)
        val WIN_L = listOf(HidKeyMap.HID_LEFT_META, HidKeyMap.HID_L)
        val CTRL_ALT_DEL = listOf(HidKeyMap.HID_LEFT_CTRL, HidKeyMap.HID_LEFT_ALT, HidKeyMap.HID_DELETE)
        val CTRL_SHIFT_ESC = listOf(HidKeyMap.HID_LEFT_CTRL, HidKeyMap.HID_LEFT_SHIFT, HidKeyMap.HID_ESC)
    }

    companion object {
        /**
         * Drops invalid and duplicate codes, then moves modifiers ahead of regular keys
         * (relative order preserved) so a combo is pressed in a host-friendly order.
         */
        fun orderCombo(hidCodes: List<Int>): List<Int> {
            val valid = hidCodes.filter { it > 0 }.distinct()
            // Fixed modifier order so the same chord always presses in the same
            // sequence regardless of the order the caller listed it.
            val modifiers = valid.filter { HidKeyMap.isModifier(it) }.sortedBy(::modifierRank)
            val regular = valid.filterNot { HidKeyMap.isModifier(it) }
            return modifiers + regular
        }

        private fun modifierRank(code: Int): Int = when (code) {
            HidKeyMap.HID_LEFT_CTRL, HidKeyMap.HID_RIGHT_CTRL -> 0
            HidKeyMap.HID_LEFT_SHIFT, HidKeyMap.HID_RIGHT_SHIFT -> 1
            HidKeyMap.HID_LEFT_ALT, HidKeyMap.HID_RIGHT_ALT -> 2
            else -> 3
        }
    }
}
