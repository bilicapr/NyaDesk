package com.nyadesk.android.ui.navigation

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Snackbar
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.navigation.compose.rememberNavController
import com.nyadesk.android.controller.RemoteSurfaceView
import com.nyadesk.android.core.ConnectRequest
import com.nyadesk.android.ui.screens.HomeScreen
import com.nyadesk.android.ui.screens.IncomingSessionDialog
import com.nyadesk.android.ui.screens.RemoteSessionScreen
import com.nyadesk.android.ui.screens.SettingsScreen
import com.nyadesk.android.ui.theme.NyaDeskTheme
import com.nyadesk.android.domain.appearance.ThemeMode
import com.nyadesk.android.ui.viewmodel.NyaDeskViewModel
import com.nyadesk.android.ui.viewmodel.UiEffect
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

@Composable
internal fun NyaDeskAppRoot(
    themeMode: ThemeMode,
    onThemeMode: (ThemeMode) -> Unit,
    selectedLanguage: String,
    onSelectLanguage: (String) -> Unit,
    viewModel: NyaDeskViewModel,
    onRequestMediaProjection: () -> Unit,
    onOpenAccessibilitySettings: () -> Unit,
    onSurfaceViewAttached: (RemoteSurfaceView?) -> Unit,
) {
    val uiState by viewModel.uiState.collectAsStateWithLifecycle()
    val navController = rememberNavController()
    val snackbarHostState = remember { SnackbarHostState() }
    var lastSnackbarIsError by remember { mutableStateOf(false) }

    val backStackEntry by navController.currentBackStackEntryAsState()
    val currentRoute = backStackEntry?.destination?.route
    var lastAutoNavigatedSessionId by rememberSaveable { mutableStateOf<String?>(null) }

    // Collect one-shot UI effects (Snackbars & MediaProjection prompts)
    LaunchedEffect(viewModel) {
        var snackbarJob: Job? = null
        viewModel.effects.collect { effect ->
            when (effect) {
                is UiEffect.Snackbar -> {
                    lastSnackbarIsError = effect.isError
                    snackbarJob?.cancel()
                    snackbarJob = launch {
                        snackbarHostState.showSnackbar(
                            message = effect.message,
                            duration = if (effect.isError) SnackbarDuration.Long else SnackbarDuration.Short,
                        )
                    }
                }
                UiEffect.RequestMediaProjection -> {
                    onRequestMediaProjection()
                }
            }
        }
    }

    // Automatically open RemoteSessionScreen once per outbound controller session
    val session = uiState.controllerState
    LaunchedEffect(session.sessionId, session.connectionState, currentRoute) {
        when (sessionRouteAction(currentRoute, session, lastAutoNavigatedSessionId)) {
            SessionRouteAction.Open -> {
                navController.navigate(Routes.SESSION) { launchSingleTop = true }
                lastAutoNavigatedSessionId = session.sessionId
            }
            SessionRouteAction.Home -> navController.returnHome()
            SessionRouteAction.Stay -> {
                if (!session.isActive) lastAutoNavigatedSessionId = null
                else if (currentRoute == Routes.SESSION) lastAutoNavigatedSessionId = session.sessionId
            }
        }
    }

    Box(modifier = Modifier.fillMaxSize()) {
        NavHost(
            navController = navController,
            startDestination = Routes.HOME,
            modifier = Modifier.fillMaxSize(),
        ) {
            composable(Routes.HOME) {
                HomeScreen(
                    uiState = uiState,
                    onOpenSettings = {
                        navController.navigate(Routes.SETTINGS) {
                            launchSingleTop = true
                        }
                    },
                    onRefreshDeviceInfo = { viewModel.refreshDeviceInfo(silent = false) },
                    onTargetInputChanged = viewModel::onTargetInputChanged,
                    onPasswordChanged = viewModel::onPasswordChanged,
                    onViewOnlyChanged = viewModel::onViewOnlyChanged,
                    onConnectClicked = { viewModel.connectRemote() },
                    onCancelConnectClicked = viewModel::disconnectController,
                    onSelectRecent = viewModel::selectRecentDevice,
                    onConnectRecent = { recent ->
                        viewModel.connectRemote(
                            targetOverride = recent.target,
                            passwordOverride = "",
                            viewOnlyOverride = recent.lastMode == ConnectRequest.MODE_VIEW,
                        )
                    },
                    onAddFavorite = viewModel::addFavorite,
                    onToggleFavorite = viewModel::toggleFavorite,
                    onRemoveRecent = viewModel::removeRecentDevice,
                    onClearRecents = viewModel::clearRecentDevices,
                    onToggleHostMode = viewModel::setHostModeEnabled,
                    onRefreshPairingCode = { viewModel.refreshPairingCode(silent = false) },
                    onRequestMediaProjection = { viewModel.requestMediaProjectionPermission() },
                    onOpenAccessibilitySettings = onOpenAccessibilitySettings,
                    onKickHostViewer = viewModel::kickHostViewer,
                    onCopiedFeedback = viewModel::notifyCopied,
                )
            }

            composable(Routes.SETTINGS) {
                SettingsScreen(
                    themeMode = themeMode,
                    onThemeMode = onThemeMode,
                    selectedLanguage = selectedLanguage,
                    onSelectLanguage = onSelectLanguage,
                    uiState = uiState,
                    onNavigateBack = { navController.popBackStack() },
                    onReloadDeviceInfo = { viewModel.refreshDeviceInfo(silent = false) },
                    onUpdateForm = viewModel::updateSettingsForm,
                    onResetForm = viewModel::resetSettingsForm,
                    onSaveSettings = viewModel::saveSettings,
                )
            }

            composable(Routes.SESSION) {
                RemoteSessionScreen(
                    controller = viewModel.controllerSessionManager,
                    state = uiState.controllerState,
                    onSetTouchMode = viewModel::setTouchMode,
                    onSendKeyTap = viewModel::sendKeyTap,
                    onSendKeyEvent = viewModel::sendKeyEvent,
                    onSendKeyCombo = viewModel::sendKeyCombo,
                    onReleaseAllInputs = viewModel::releaseAllInputs,
                    onRequestForceIdr = viewModel::requestForceIdr,
                    onRequestQuality = { res, codec, fps ->
                        viewModel.requestQuality(resolution = res, codec = codec, fps = fps)
                    },
                    onReconnect = viewModel::retryLastConnection,
                    onDisconnectAndExit = {
                        viewModel.disconnectController()
                        navController.returnHome()
                    },
                    onSurfaceViewAttached = onSurfaceViewAttached,
                )
            }
        }

        // Global Incoming Host Session Approval Dialog
        val pendingIncoming = uiState.hostState.pendingIncoming
        if (pendingIncoming != null) {
            IncomingSessionDialog(
                incoming = pendingIncoming,
                onAllowControl = { sid -> viewModel.approveIncomingSession(sid, allowControl = true) },
                onAllowViewOnly = { sid -> viewModel.approveIncomingSession(sid, allowControl = false) },
                onReject = { sid, reason -> viewModel.rejectIncomingSession(sid, reason) },
            )
        }

        // Global Snackbar Host
        val extended = NyaDeskTheme.extendedColors
        SnackbarHost(
            hostState = snackbarHostState,
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .navigationBarsPadding()
                .padding(horizontal = 16.dp, vertical = 12.dp),
        ) { data ->
            Snackbar(
                snackbarData = data,
                containerColor = if (lastSnackbarIsError) MaterialTheme.colorScheme.errorContainer else extended.hudSurfaceElevated,
                contentColor = if (lastSnackbarIsError) MaterialTheme.colorScheme.onErrorContainer else extended.hudOnSurface,
            )
        }
    }
}
