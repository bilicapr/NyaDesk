package com.nyadesk.android.controller

import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.SessionStateEvent
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ControllerServicePolicyTest {

    @Test
    fun keepsRunningWhileConnectingOrConnected() {
        assertFalse(ControllerServicePolicy.shouldStop(state(SessionStateEvent.STATE_CONNECTING)))
        assertFalse(ControllerServicePolicy.shouldStop(state(SessionStateEvent.STATE_AUTHORIZING)))
        assertFalse(ControllerServicePolicy.shouldStop(state(SessionStateEvent.STATE_CONNECTED)))
        assertFalse(ControllerServicePolicy.shouldStop(state(ControllerSessionState.STATE_IDLE)))
    }

    @Test
    fun stopsOnFailedOrClosed() {
        assertTrue(ControllerServicePolicy.shouldStop(state(SessionStateEvent.STATE_FAILED)))
        assertTrue(ControllerServicePolicy.shouldStop(state(SessionStateEvent.STATE_CLOSED)))
    }

    private fun state(connectionState: String): ControllerSessionState =
        ControllerSessionState(sessionId = "123456789", connectionState = connectionState)
}
