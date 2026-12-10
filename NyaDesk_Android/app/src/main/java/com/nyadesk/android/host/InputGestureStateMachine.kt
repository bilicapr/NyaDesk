package com.nyadesk.android.host

import com.nyadesk.android.core.HidKeyMap
import com.nyadesk.android.core.InputEvent
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.truncate

enum class HostGlobalAction {
    BACK,
    HOME,
    RECENTS,
    LOCK_SCREEN,
}

enum class HostEditAction {
    ENTER,
    BACKSPACE,
    DELETE,
    TAB,
    MOVE_LEFT,
    MOVE_RIGHT,
    MOVE_UP,
    MOVE_DOWN,
    SELECT_ALL,
    COPY,
    PASTE,
    CUT,
}

/**
 * Pure platform-independent actions emitted by [InputGestureStateMachine]
 * and executed by [NyaDeskAccessibilityService].
 */
sealed interface HostInputAction {
    data class Tap(
        val x: Float,
        val y: Float,
        val durationMs: Long,
    ) : HostInputAction

    data class LongPress(
        val x: Float,
        val y: Float,
        val durationMs: Long,
    ) : HostInputAction

    data class Drag(
        val startX: Float,
        val startY: Float,
        val endX: Float,
        val endY: Float,
        val durationMs: Long,
    ) : HostInputAction

    data class ScrollSwipe(
        val startX: Float,
        val startY: Float,
        val endX: Float,
        val endY: Float,
        val durationMs: Long,
    ) : HostInputAction

    data class GlobalAction(val action: HostGlobalAction) : HostInputAction

    data class InsertText(val text: String) : HostInputAction

    data class EditKey(val action: HostEditAction) : HostInputAction
}

/**
 * Pure JVM-testable input gesture & keyboard state machine for the Android host.
 *
 * Translates NyaDesk Protocol v0.2 §2.2 remote input events (`mouse_move`, `mouse_button`,
 * `wheel`, `key`, `key_text`) into Android Accessibility gestures, global actions, and text edits.
 */
class InputGestureStateMachine(
    screenWidth: Int = 1080,
    screenHeight: Int = 1920,
) {
    var screenWidth: Int = screenWidth.coerceAtLeast(1)
        private set
    var screenHeight: Int = screenHeight.coerceAtLeast(1)
        private set

    var pointerX: Float = this.screenWidth / 2f
        private set
    var pointerY: Float = this.screenHeight / 2f
        private set

    private val heldKeys = mutableSetOf<Int>()
    private val heldButtons = mutableSetOf<Int>()

    private var leftPressActive = false
    private var leftPressX = 0f
    private var leftPressY = 0f
    private var leftPressTimeMs = 0L
    private var leftMovedBeyondSlop = false

    private var rightPressActive = false
    private var rightPressTimeMs = 0L

    private var metaTapPending = false

    private var wheelRemainderX = 0.0
    private var wheelRemainderY = 0.0

    val activeHeldKeys: Set<Int>
        get() = heldKeys.toSet()

    val activeHeldButtons: Set<Int>
        get() = heldButtons.toSet()

    fun updateScreenSize(width: Int, height: Int) {
        if (width <= 0 || height <= 0) return
        screenWidth = width
        screenHeight = height
        pointerX = pointerX.coerceIn(0f, (screenWidth - 1).toFloat())
        pointerY = pointerY.coerceIn(0f, (screenHeight - 1).toFloat())
    }

    /**
     * Processes one remote [InputEvent] at [nowMs] and returns zero or more [HostInputAction]s.
     */
    fun onEvent(event: InputEvent, nowMs: Long): List<HostInputAction> {
        return when (event) {
            is InputEvent.MouseMove -> handleMouseMove(event)
            is InputEvent.MouseButton -> handleMouseButton(event, nowMs)
            is InputEvent.Wheel -> handleWheel(event)
            is InputEvent.Key -> handleKey(event)
            is InputEvent.KeyText -> handleKeyText(event)
        }
    }

    /**
     * Clears all held keys, buttons, fractional scroll remainders, and pending gestures.
     * Must be invoked on session disconnect or control permission revocation.
     */
    fun releaseAll() {
        heldKeys.clear()
        heldButtons.clear()
        leftPressActive = false
        leftMovedBeyondSlop = false
        rightPressActive = false
        metaTapPending = false
        wheelRemainderX = 0.0
        wheelRemainderY = 0.0
    }

    private fun handleMouseMove(event: InputEvent.MouseMove): List<HostInputAction> {
        if (event.screen !in 0 until MAX_SCREENS) return emptyList()
        if (!event.x.isFinite() || !event.y.isFinite()) return emptyList()
        if (event.x < 0.0 || event.x > 1.0 || event.y < 0.0 || event.y > 1.0) return emptyList()

        val px = (event.x * (screenWidth - 1).coerceAtLeast(1)).toFloat()
            .coerceIn(0f, (screenWidth - 1).toFloat())
        val py = (event.y * (screenHeight - 1).coerceAtLeast(1)).toFloat()
            .coerceIn(0f, (screenHeight - 1).toFloat())
        pointerX = px
        pointerY = py

        if (leftPressActive && !leftMovedBeyondSlop) {
            val dist = hypot((px - leftPressX).toDouble(), (py - leftPressY).toDouble())
            if (dist >= DRAG_SLOP_PX) {
                leftMovedBeyondSlop = true
            }
        }
        return emptyList()
    }

    private fun handleMouseButton(event: InputEvent.MouseButton, nowMs: Long): List<HostInputAction> {
        val button = event.button
        if (button !in 1..5) return emptyList()

        if (event.down) {
            heldButtons.add(button)
            when (button) {
                InputEvent.BUTTON_LEFT -> {
                    leftPressActive = true
                    leftPressX = pointerX
                    leftPressY = pointerY
                    leftPressTimeMs = nowMs
                    leftMovedBeyondSlop = false
                }
                InputEvent.BUTTON_RIGHT -> {
                    rightPressActive = true
                    rightPressTimeMs = nowMs
                }
            }
            return emptyList()
        }

        // Release: ignore stray releases for buttons not currently held.
        if (!heldButtons.remove(button)) return emptyList()

        return when (button) {
            InputEvent.BUTTON_LEFT -> {
                if (!leftPressActive) return emptyList()
                leftPressActive = false
                val elapsed = (nowMs - leftPressTimeMs).coerceAtLeast(0L)
                val dist = hypot(
                    (pointerX - leftPressX).toDouble(),
                    (pointerY - leftPressY).toDouble(),
                )
                when {
                    leftMovedBeyondSlop || dist >= DRAG_SLOP_PX -> listOf(
                        HostInputAction.Drag(
                            startX = leftPressX,
                            startY = leftPressY,
                            endX = pointerX,
                            endY = pointerY,
                            durationMs = elapsed.coerceIn(MIN_DRAG_DURATION_MS, MAX_DRAG_DURATION_MS),
                        ),
                    )
                    elapsed >= LONG_PRESS_THRESHOLD_MS -> listOf(
                        HostInputAction.LongPress(
                            x = pointerX,
                            y = pointerY,
                            durationMs = LONG_PRESS_DURATION_MS,
                        ),
                    )
                    else -> listOf(
                        HostInputAction.Tap(
                            x = pointerX,
                            y = pointerY,
                            durationMs = TAP_DURATION_MS,
                        ),
                    )
                }
            }
            InputEvent.BUTTON_RIGHT -> {
                if (!rightPressActive) return emptyList()
                rightPressActive = false
                val elapsed = (nowMs - rightPressTimeMs).coerceAtLeast(0L)
                if (elapsed >= LONG_PRESS_THRESHOLD_MS) {
                    listOf(
                        HostInputAction.LongPress(
                            x = pointerX,
                            y = pointerY,
                            durationMs = LONG_PRESS_DURATION_MS,
                        ),
                    )
                } else {
                    listOf(HostInputAction.GlobalAction(HostGlobalAction.BACK))
                }
            }
            InputEvent.BUTTON_MIDDLE -> listOf(
                HostInputAction.GlobalAction(HostGlobalAction.HOME),
            )
            InputEvent.BUTTON_BACK -> listOf(
                HostInputAction.GlobalAction(HostGlobalAction.BACK),
            )
            else -> emptyList()
        }
    }

    private fun handleWheel(event: InputEvent.Wheel): List<HostInputAction> {
        if (!event.dx.isFinite() || !event.dy.isFinite()) return emptyList()
        if (abs(event.dx) > MAX_WHEEL || abs(event.dy) > MAX_WHEEL) return emptyList()

        val sumX = event.dx + wheelRemainderX
        val sumY = event.dy + wheelRemainderY
        val ticksX = truncate(sumX)
        val ticksY = truncate(sumY)
        wheelRemainderX = sumX - ticksX
        wheelRemainderY = sumY - ticksY

        if (ticksX == 0.0 && ticksY == 0.0) return emptyList()

        // Clamp swipe distance so it stays inside the screen bounds cleanly.
        val maxSpanX = screenWidth * 0.4f
        val maxSpanY = screenHeight * 0.4f
        // Positive dy = wheel up -> finger swipes down (+Y) to reveal upper content.
        // Negative dy = wheel down -> finger swipes up (-Y) to scroll down the page.
        val deltaX = (ticksX * WHEEL_SWIPE_STEP_PX).toFloat().coerceIn(-maxSpanX, maxSpanX)
        val deltaY = (ticksY * WHEEL_SWIPE_STEP_PX).toFloat().coerceIn(-maxSpanY, maxSpanY)

        val marginX = min(EDGE_MARGIN_PX, (screenWidth / 4f))
        val marginY = min(EDGE_MARGIN_PX, (screenHeight / 4f))
        val startX = pointerX.coerceIn(marginX, max(marginX, screenWidth - marginX))
        val startY = pointerY.coerceIn(marginY, max(marginY, screenHeight - marginY))
        val endX = (startX + deltaX).coerceIn(1f, (screenWidth - 1).toFloat())
        val endY = (startY + deltaY).coerceIn(1f, (screenHeight - 1).toFloat())

        if (hypot((endX - startX).toDouble(), (endY - startY).toDouble()) < 2.0) {
            return emptyList()
        }

        return listOf(
            HostInputAction.ScrollSwipe(
                startX = startX,
                startY = startY,
                endX = endX,
                endY = endY,
                durationMs = WHEEL_SWIPE_DURATION_MS,
            ),
        )
    }

    private fun handleKey(event: InputEvent.Key): List<HostInputAction> {
        val code = event.code
        if (code !in MIN_HID_CODE..MAX_HID_CODE) return emptyList()

        if (!event.down) {
            val wasHeld = heldKeys.remove(code)
            if (wasHeld && metaTapPending && isMetaKey(code)) {
                metaTapPending = false
                return listOf(HostInputAction.GlobalAction(HostGlobalAction.HOME))
            }
            return emptyList()
        }

        heldKeys.add(code)

        if (isMetaKey(code)) {
            metaTapPending = true
            return emptyList()
        } else {
            metaTapPending = false
        }

        if (HidKeyMap.isModifier(code)) {
            return emptyList()
        }

        val ctrlHeld = isCtrlHeld()
        val altHeld = isAltHeld()
        val metaHeld = isMetaHeld()
        val shiftHeld = isShiftHeld()

        // Modifier combinations first
        if (altHeld && code == HidKeyMap.HID_TAB) {
            return listOf(HostInputAction.GlobalAction(HostGlobalAction.RECENTS))
        }
        if (ctrlHeld && !altHeld && !metaHeld) {
            return when (code) {
                HidKeyMap.HID_A -> listOf(HostInputAction.EditKey(HostEditAction.SELECT_ALL))
                HidKeyMap.HID_C -> listOf(HostInputAction.EditKey(HostEditAction.COPY))
                HidKeyMap.HID_V -> listOf(HostInputAction.EditKey(HostEditAction.PASTE))
                HidKeyMap.HID_X -> listOf(HostInputAction.EditKey(HostEditAction.CUT))
                else -> emptyList()
            }
        }
        if (metaHeld && code == HidKeyMap.HID_L) {
            return listOf(HostInputAction.GlobalAction(HostGlobalAction.LOCK_SCREEN))
        }

        // Navigation & special keys
        return when (code) {
            HidKeyMap.HID_ESC -> listOf(HostInputAction.GlobalAction(HostGlobalAction.BACK))
            HidKeyMap.HID_HOME -> listOf(HostInputAction.GlobalAction(HostGlobalAction.HOME))
            HidKeyMap.HID_ENTER, HidKeyMap.HID_KP_ENTER ->
                listOf(HostInputAction.EditKey(HostEditAction.ENTER))
            HidKeyMap.HID_BACKSPACE ->
                listOf(HostInputAction.EditKey(HostEditAction.BACKSPACE))
            HidKeyMap.HID_DELETE ->
                listOf(HostInputAction.EditKey(HostEditAction.DELETE))
            HidKeyMap.HID_TAB ->
                listOf(HostInputAction.EditKey(HostEditAction.TAB))
            HidKeyMap.HID_LEFT ->
                listOf(HostInputAction.EditKey(HostEditAction.MOVE_LEFT))
            HidKeyMap.HID_RIGHT ->
                listOf(HostInputAction.EditKey(HostEditAction.MOVE_RIGHT))
            HidKeyMap.HID_UP ->
                listOf(HostInputAction.EditKey(HostEditAction.MOVE_UP))
            HidKeyMap.HID_DOWN ->
                listOf(HostInputAction.EditKey(HostEditAction.MOVE_DOWN))
            else -> {
                if (!ctrlHeld && !altHeld && !metaHeld) {
                    val ch = HidKeyMap.hidToPrintableChar(code, shift = shiftHeld)
                    if (ch != null) {
                        return listOf(HostInputAction.InsertText(ch.toString()))
                    }
                }
                emptyList()
            }
        }
    }

    private fun handleKeyText(event: InputEvent.KeyText): List<HostInputAction> {
        if (event.text.isEmpty()) return emptyList()
        return listOf(HostInputAction.InsertText(event.text))
    }

    private fun isShiftHeld(): Boolean =
        HidKeyMap.HID_LEFT_SHIFT in heldKeys || HidKeyMap.HID_RIGHT_SHIFT in heldKeys

    private fun isCtrlHeld(): Boolean =
        HidKeyMap.HID_LEFT_CTRL in heldKeys || HidKeyMap.HID_RIGHT_CTRL in heldKeys

    private fun isAltHeld(): Boolean =
        HidKeyMap.HID_LEFT_ALT in heldKeys || HidKeyMap.HID_RIGHT_ALT in heldKeys

    private fun isMetaHeld(): Boolean =
        HidKeyMap.HID_LEFT_META in heldKeys || HidKeyMap.HID_RIGHT_META in heldKeys

    private fun isMetaKey(code: Int): Boolean =
        code == HidKeyMap.HID_LEFT_META || code == HidKeyMap.HID_RIGHT_META

    companion object {
        const val DRAG_SLOP_PX = 12.0
        const val LONG_PRESS_THRESHOLD_MS = 450L
        const val TAP_DURATION_MS = 40L
        const val LONG_PRESS_DURATION_MS = 650L
        const val MIN_DRAG_DURATION_MS = 100L
        const val MAX_DRAG_DURATION_MS = 600L
        const val WHEEL_SWIPE_STEP_PX = 140.0
        const val WHEEL_SWIPE_DURATION_MS = 120L
        private const val EDGE_MARGIN_PX = 24f
        private const val MAX_SCREENS = 16
        private const val MIN_HID_CODE = 4
        private const val MAX_HID_CODE = 0xFF
        private const val MAX_WHEEL = (Int.MAX_VALUE / 120).toDouble()
    }
}
