package com.nyadesk.android.ui.navigation

import androidx.navigation.NavHostController
import com.nyadesk.android.core.ControllerSessionState

internal object Routes {
    const val HOME = "home"
    const val SETTINGS = "settings"
    const val SESSION = "session"
}

internal enum class SessionRouteAction { Stay, Open, Home }

/** Don't navigate before the graph attaches. Preserve the closed/failed screen for retry,
 * but unwind a restored session destination when the process has no session anymore. */
internal fun sessionRouteAction(route: String?, state: ControllerSessionState, handledId: String?): SessionRouteAction = when {
    route == null -> SessionRouteAction.Stay
    route == Routes.SESSION && state.connectionState == ControllerSessionState.STATE_IDLE -> SessionRouteAction.Home
    route != Routes.SESSION && state.isActive && !state.sessionId.isNullOrBlank() && state.sessionId != handledId -> SessionRouteAction.Open
    else -> SessionRouteAction.Stay
}

internal fun NavHostController.returnHome() {
    if (currentDestination?.route == Routes.HOME) return
    if (!popBackStack(Routes.HOME, inclusive = false)) {
        navigate(Routes.HOME) { popUpTo(graph.id); launchSingleTop = true }
    }
}
