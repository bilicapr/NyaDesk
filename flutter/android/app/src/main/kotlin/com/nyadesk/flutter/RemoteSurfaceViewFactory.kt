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

    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        val surface = RemoteSurfaceView(activity)
        active?.unbind()
        active = surface
        surface.bind(manager)
        val stateJob = activity.lifecycleScope.launch {
            manager.state.collect { state ->
                if (active === surface) {
                    surface.setVideoSize(state.videoWidth, state.videoHeight)
                    surface.setTouchMode(state.touchMode)
                    surface.setControlEnabled(state.isConnected && state.permission.view && state.permission.control)
                }
            }
        }
        return object : PlatformView {
            override fun getView(): View = surface
            override fun dispose() {
                stateJob.cancel()
                if (active === surface) active = null
                surface.unbind()
            }
        }
    }

    fun resetZoom() { active?.resetZoom() }

    fun handleKey(event: KeyEvent): Boolean {
        val view = active?.takeIf { it.hasFocus() } ?: return false
        return manager.state.value.isConnected && view.handleKeyEvent(event)
    }
}
