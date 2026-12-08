package com.nyadesk.android.ui.navigation

import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.SessionStateEvent
import org.junit.Assert.assertEquals
import org.junit.Test

class SessionRouterTest {
    private val active = ControllerSessionState(sessionId = "session-a", connectionState = SessionStateEvent.STATE_CONNECTED)

    @Test fun opensOnlyForAnAttachedGraphAndANewSession() {
        assertEquals(SessionRouteAction.Stay, sessionRouteAction(null, active, null))
        assertEquals(SessionRouteAction.Open, sessionRouteAction(Routes.HOME, active, null))
        assertEquals(SessionRouteAction.Stay, sessionRouteAction(Routes.HOME, active, active.sessionId))
        assertEquals(SessionRouteAction.Stay, sessionRouteAction(Routes.SESSION, active, null))
        assertEquals(SessionRouteAction.Stay, sessionRouteAction(Routes.HOME, active.copy(sessionId = ""), null))
    }

    @Test fun restoredIdleSessionReturnsHomeButTerminalStatesRemainVisible() {
        assertEquals(SessionRouteAction.Home, sessionRouteAction(Routes.SESSION, ControllerSessionState(), null))
        for (state in listOf(SessionStateEvent.STATE_CLOSED, SessionStateEvent.STATE_FAILED)) {
            assertEquals(SessionRouteAction.Stay, sessionRouteAction(Routes.SESSION, active.copy(connectionState = state), null))
        }
    }
}
