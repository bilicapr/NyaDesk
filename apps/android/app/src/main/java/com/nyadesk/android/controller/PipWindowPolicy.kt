package com.nyadesk.android.controller

import com.nyadesk.android.core.ControllerSessionState
import kotlin.math.roundToInt

/**
 * Picture-in-Picture rules shared by the controller Activity and its unit tests.
 *
 * The system only accepts aspect ratios between 1:2.39 and 2.39:1; anything
 * outside that range is silently rejected by `enterPictureInPictureMode`.
 */
object PipWindowPolicy {
    private const val MIN_ASPECT = 1f / 2.39f
    private const val MAX_ASPECT = 2.39f
    private const val SCALE = 1000

    /** PiP only makes sense while the session is connected and viewable. */
    fun canEnterPip(state: ControllerSessionState): Boolean = state.canView

    /** Returns a normalized width/height pair inside the platform PiP range. */
    fun aspectRatio(width: Int, height: Int): Pair<Int, Int> {
        val w = if (width > 0) width else 16
        val h = if (height > 0) height else 9
        val ratio = (w.toFloat() / h.toFloat()).coerceIn(MIN_ASPECT, MAX_ASPECT)
        return if (ratio >= 1f) {
            (ratio * SCALE).roundToInt() to SCALE
        } else {
            SCALE to (SCALE / ratio).roundToInt()
        }
    }
}
