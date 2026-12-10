package com.nyadesk.flutter

import android.content.Context
import android.view.KeyEvent
import android.view.View
import androidx.lifecycle.lifecycleScope
import com.nyadesk.android.controller.RemoteSurfaceView
import com.nyadesk.android.core.ControllerSessionManager
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import kotlinx.coroutines.launch

internal const val REMOTE_SURFACE_VIEW = "nyadesk/remote_surface"

/** Android owns the hardware decoder's SurfaceView and all native pointer gestures. */
internal class RemoteSurfaceViewFactory(
    private val activity: MainActivity,
    private val manager: ControllerSessionManager,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    private var active: RemoteSurfaceView? = null
    private var activeSessionId: String? = null

    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val sessionId = (args as? Map<*, *>)?.get("sessionId") as? String
        if (sessionId.isNullOrBlank() || manager.state.value.sessionId != sessionId) {
            return object : PlatformView {
                private val emptyView = View(context)
                override fun getView(): View = emptyView
                override fun dispose() = Unit
            }
        }

        val surface = RemoteSurfaceView(context)
        active?.unbind()
        active = surface
        activeSessionId = sessionId
        surface.bind(manager, sessionId)
        val stateJob = activity.lifecycleScope.launch {
            manager.state.collect { state ->
                if (active === surface) surface.updateSession(state)
            }
        }
        return object : PlatformView {
            override fun getView(): View = surface
            override fun dispose() {
                stateJob.cancel()
                if (active === surface) {
                    active = null
                    activeSessionId = null
                }
                surface.unbind()
            }
        }
    }

    fun resetZoom(sessionId: String) {
        viewForSession(sessionId)?.resetZoom()
    }

    fun clickMouse(sessionId: String, button: Int): Boolean =
        viewForSession(sessionId)?.clickMouse(button) ?: false

    fun scrollMouse(sessionId: String, direction: Int): Boolean =
        viewForSession(sessionId)?.scrollMouse(direction) ?: false

    fun setMouseBar(sessionId: String, visible: Boolean): Boolean {
        val view = viewForSession(sessionId) ?: return false
        view.setMouseBarVisible(visible)
        return true
    }

    fun releaseInputs(sessionId: String?) {
        if (sessionId == null || sessionId == activeSessionId) active?.releaseInputs()
    }

    /** Stops decoder rendering while the app is backgrounded; the session stays alive. */
    fun suspendVideoSurface() {
        active?.suspendSurface()
    }

    /** Reattaches the decoder after returning to the foreground (or expanding PiP). */
    fun resumeVideoSurface() {
        active?.resumeSurface()
    }

    private fun viewForSession(sessionId: String): RemoteSurfaceView? =
        active?.takeIf { activeSessionId == sessionId }

    fun handleKey(event: KeyEvent): Boolean {
        val view = active?.takeIf { it.hasFocus() } ?: return false
        return view.handleKeyEvent(event)
    }
}
