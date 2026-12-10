package com.nyadesk.android.host

import android.content.Context
import android.os.Build
import android.os.SystemClock
import android.util.DisplayMetrics
import android.view.WindowManager
import com.nyadesk.android.core.InputEvent

/**
 * Coordinates [InputGestureStateMachine] and [NyaDeskAccessibilityService] to inject
 * remote mouse, wheel, keyboard, and UTF-8 text events on the Android host.
 *
 * Gracefully degrades to no-op view-only mode when Accessibility permission is not granted.
 */
class InputInjector(
    private val context: Context,
    private val clockMs: () -> Long = { SystemClock.elapsedRealtime() },
) {
    private val lock = Any()
    private val stateMachine = InputGestureStateMachine()

    init {
        refreshDisplaySize()
    }

    val isReady: Boolean
        get() = NyaDeskAccessibilityService.instance != null

    fun refreshDisplaySize() {
        val (w, h) = queryScreenDimensions()
        synchronized(lock) {
            stateMachine.updateScreenSize(w, h)
        }
    }

    fun updateDisplaySize(width: Int, height: Int) {
        if (width <= 0 || height <= 0) return
        synchronized(lock) {
            stateMachine.updateScreenSize(width, height)
        }
    }

    fun inject(event: InputEvent): Boolean {
        val service = NyaDeskAccessibilityService.instance ?: return false
        val actions = synchronized(lock) {
            stateMachine.onEvent(event, clockMs())
        }
        for (action in actions) {
            service.executeAction(action)
        }
        return true
    }

    fun performLockScreen() {
        NyaDeskAccessibilityService.instance?.performGlobalLockScreen()
    }

    fun releaseAll() {
        synchronized(lock) {
            stateMachine.releaseAll()
        }
        NyaDeskAccessibilityService.instance?.cancelPendingGestures()
    }

    private fun queryScreenDimensions(): Pair<Int, Int> {
        val wm = context.getSystemService(WindowManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R && wm != null) {
            val bounds = wm.currentWindowMetrics.bounds
            if (bounds.width() > 0 && bounds.height() > 0) {
                return bounds.width() to bounds.height()
            }
        }
        val dm = DisplayMetrics()
        @Suppress("DEPRECATION")
        wm?.defaultDisplay?.getRealMetrics(dm)
        val w = if (dm.widthPixels > 0) dm.widthPixels else context.resources.displayMetrics.widthPixels.coerceAtLeast(720)
        val h = if (dm.heightPixels > 0) dm.heightPixels else context.resources.displayMetrics.heightPixels.coerceAtLeast(1280)
        return w to h
    }
}
