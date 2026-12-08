package com.nyadesk.android.ui

import android.Manifest
import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.text.TextUtils
import android.view.KeyEvent
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Snackbar
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.navigation.compose.rememberNavController
import com.nyadesk.android.NyaDeskApplication
import com.nyadesk.android.controller.RemoteSurfaceView
import com.nyadesk.android.core.ConnectRequest
import com.nyadesk.android.ui.screens.HomeScreen
import com.nyadesk.android.ui.screens.IncomingSessionDialog
import com.nyadesk.android.ui.screens.RemoteSessionScreen
import com.nyadesk.android.ui.screens.SettingsScreen
import com.nyadesk.android.ui.theme.NyaDeskTheme
import com.nyadesk.android.ui.viewmodel.NyaDeskViewModel
import com.nyadesk.android.ui.viewmodel.UiEffect

private object Routes {
    const val HOME = "home"
    const val SETTINGS = "settings"
    const val SESSION = "session"
}

class MainActivity : ComponentActivity() {

    private val appContainer by lazy {
        (application as NyaDeskApplication).container
    }

    private val viewModel: NyaDeskViewModel by viewModels {
        NyaDeskViewModel.factory(appContainer)
    }

    private var activeRemoteSurfaceView: RemoteSurfaceView? = null
    private var pendingMediaProjectionAfterNotificationPerm = false

    private val mediaProjectionLauncher =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
            val data = result.data
            if (result.resultCode == Activity.RESULT_OK && data != null) {
                viewModel.onMediaProjectionResult(result.resultCode, data)
            } else {
                viewModel.onMediaProjectionDenied()
            }
        }

    private val notificationPermissionLauncher =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { _ ->
            if (pendingMediaProjectionAfterNotificationPerm) {
                pendingMediaProjectionAfterNotificationPerm = false
                launchMediaProjectionPrompt()
            }
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)

        requestNotificationPermissionIfNeeded(thenLaunchMediaProjection = false)

        setContent {
            NyaDeskTheme {
                NyaDeskAppRoot(
                    viewModel = viewModel,
                    onRequestMediaProjection = { requestHostScreenCapture() },
                    onOpenAccessibilitySettings = { openAccessibilitySettings() },
                    onSurfaceViewAttached = { view -> activeRemoteSurfaceView = view },
                )
            }
        }
    }

    override fun onResume() {
        super.onResume()
        viewModel.updateAccessibilityStatus(isNyaDeskAccessibilityEnabled(this))
        viewModel.refreshDeviceInfo(silent = true)
    }

    override fun onStop() {
        if (!isChangingConfigurations) {
            viewModel.releaseAllInputs()
        }
        super.onStop()
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val remoteView = activeRemoteSurfaceView
        if (remoteView != null &&
            viewModel.uiState.value.controllerState.isConnected &&
            !isSystemNavigationKey(event.keyCode) &&
            remoteView.handleKeyEvent(event)
        ) {
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    private fun isSystemNavigationKey(keyCode: Int): Boolean = when (keyCode) {
        KeyEvent.KEYCODE_BACK,
        KeyEvent.KEYCODE_HOME,
        KeyEvent.KEYCODE_VOLUME_UP,
        KeyEvent.KEYCODE_VOLUME_DOWN,
        KeyEvent.KEYCODE_VOLUME_MUTE,
        KeyEvent.KEYCODE_POWER,
        -> true
        else -> false
    }

    private fun requestHostScreenCapture() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS,
            ) != PackageManager.PERMISSION_GRANTED
        ) {
            pendingMediaProjectionAfterNotificationPerm = true
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
            return
        }
        launchMediaProjectionPrompt()
    }

    private fun requestNotificationPermissionIfNeeded(thenLaunchMediaProjection: Boolean) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            if (thenLaunchMediaProjection) launchMediaProjectionPrompt()
            return
        }
        val granted = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
        if (!granted) {
            pendingMediaProjectionAfterNotificationPerm = thenLaunchMediaProjection
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else if (thenLaunchMediaProjection) {
            launchMediaProjectionPrompt()
        }
    }

    private fun launchMediaProjectionPrompt() {
        val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as? MediaProjectionManager
            ?: return
        mediaProjectionLauncher.launch(manager.createScreenCaptureIntent())
    }

    private fun openAccessibilitySettings() {
        val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        runCatching { startActivity(intent) }
    }

    companion object {
        private const val ACCESSIBILITY_SERVICE_CLASS =
            "com.nyadesk.android.host.NyaDeskAccessibilityService"

        fun isNyaDeskAccessibilityEnabled(context: Context): Boolean {
            val enabledServices = Settings.Secure.getString(
                context.contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
            ).orEmpty()
            if (enabledServices.isBlank()) return false

            val expected = ComponentName(context.packageName, ACCESSIBILITY_SERVICE_CLASS)
            val splitter = TextUtils.SimpleStringSplitter(':')
            splitter.setString(enabledServices)
            while (splitter.hasNext()) {
                val entry = splitter.next()
                val component = ComponentName.unflattenFromString(entry)
                if (component != null && component == expected) {
                    return true
                }
            }
            return false
        }
    }
}

@Composable
private fun NyaDeskAppRoot(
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
    var lastAutoNavigatedSessionId by remember { mutableStateOf<String?>(null) }

    // Collect one-shot UI effects (Snackbars & MediaProjection prompts)
    LaunchedEffect(viewModel) {
        viewModel.effects.collect { effect ->
            when (effect) {
                is UiEffect.Snackbar -> {
                    lastSnackbarIsError = effect.isError
                    snackbarHostState.currentSnackbarData?.dismiss()
                    snackbarHostState.showSnackbar(
                        message = effect.message,
                        duration = if (effect.isError) SnackbarDuration.Long else SnackbarDuration.Short,
                    )
                }
                UiEffect.RequestMediaProjection -> {
                    onRequestMediaProjection()
                }
            }
        }
    }

    // Automatically open RemoteSessionScreen once per outbound controller session
    val activeSessionId = uiState.controllerState.sessionId
    LaunchedEffect(uiState.controllerState.isActive, activeSessionId, currentRoute) {
        if (uiState.controllerState.isActive &&
            activeSessionId != null &&
            activeSessionId != lastAutoNavigatedSessionId &&
            currentRoute != Routes.SESSION
        ) {
            lastAutoNavigatedSessionId = activeSessionId
            navController.navigate(Routes.SESSION) {
                launchSingleTop = true
            }
        } else if (!uiState.controllerState.isActive) {
            lastAutoNavigatedSessionId = null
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
                            viewOnlyOverride = recent.lastMode == ConnectRequest.MODE_VIEW,
                        )
                    },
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
                        navController.popBackStack(Routes.HOME, inclusive = false)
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
                containerColor = if (lastSnackbarIsError) extended.danger else extended.hudSurfaceElevated,
                contentColor = Color.White,
            )
        }
    }
}
