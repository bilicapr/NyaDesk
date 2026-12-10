package com.nyadesk.android.controller

import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.SessionStateEvent

/**
 * Decides when the controller keep-alive service may stop by itself.
 *
 * Only terminal session states are trusted here. A plain `idle` state also occurs
 * transiently while a connection is re-negotiated, so explicit disconnects stop the
 * service through [ControllerForegroundService.stop] instead.
 */
internal object ControllerServicePolicy {
    fun shouldStop(state: ControllerSessionState): Boolean =
        state.connectionState == SessionStateEvent.STATE_FAILED ||
            state.connectionState == SessionStateEvent.STATE_CLOSED
}
