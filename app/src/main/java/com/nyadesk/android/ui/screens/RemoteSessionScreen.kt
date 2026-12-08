package com.nyadesk.android.ui.screens

import android.app.Activity
import android.content.Context
import android.content.ContextWrapper
import android.view.WindowManager
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.nyadesk.android.R
import com.nyadesk.android.controller.RemoteSurfaceView
import com.nyadesk.android.core.ControllerSessionManager
import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.HidKeyMap
import com.nyadesk.android.core.SessionStateEvent
import com.nyadesk.android.core.TouchInputMode
import com.nyadesk.android.ui.theme.NyaDeskTheme

@Composable
fun RemoteSessionScreen(
    controller: ControllerSessionManager,
    state: ControllerSessionState,
    onSetTouchMode: (TouchInputMode) -> Unit,
    onSendKeyTap: (Int) -> Unit,
    onSendKeyEvent: (Int, Boolean) -> Unit,
    onSendKeyCombo: (List<Int>) -> Unit,
    onReleaseAllInputs: () -> Unit,
    onRequestForceIdr: () -> Unit,
    onRequestQuality: (resolution: String?, codec: String?, fps: Int?) -> Unit,
    onReconnect: () -> Unit,
    onDisconnectAndExit: () -> Unit,
    onSurfaceViewAttached: (RemoteSurfaceView?) -> Unit = {},
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val extended = NyaDeskTheme.extendedColors

    var hudExpanded by rememberSaveable { mutableStateOf(false) }
    var showQuickKeys by rememberSaveable { mutableStateOf(false) }
    var keyboardVisible by rememberSaveable { mutableStateOf(false) }
    var localViewOnly by rememberSaveable { mutableStateOf(false) }
    var requestedRes by rememberSaveable(state.sessionId) { mutableStateOf<String?>(null) }
    var requestedCodec by rememberSaveable(state.sessionId) { mutableStateOf<String?>(null) }
    var requestedFps by rememberSaveable(state.sessionId) { mutableStateOf<Int?>(null) }
    var showControlPanel by remember { mutableStateOf(false) }
    var showExitConfirm by remember { mutableStateOf(false) }
    var zoomScale by remember { mutableFloatStateOf(1f) }

    // Sticky modifier latches (Ctrl / Alt / Win) so mobile users can combine modifiers with soft/quick keys
    var ctrlLatched by remember { mutableStateOf(false) }
    var altLatched by remember { mutableStateOf(false) }
    var winLatched by remember { mutableStateOf(false) }

    var surfaceViewRef by remember { mutableStateOf<RemoteSurfaceView?>(null) }

    fun releaseLatchedModifiers() {
        if (ctrlLatched) {
            onSendKeyEvent(HidKeyMap.HID_LEFT_CTRL, false)
            ctrlLatched = false
        }
        if (altLatched) {
            onSendKeyEvent(HidKeyMap.HID_LEFT_ALT, false)
            altLatched = false
        }
        if (winLatched) {
            onSendKeyEvent(HidKeyMap.HID_LEFT_META, false)
            winLatched = false
        }
    }

    // Release latched modifiers if control permission drops or session closes
    LaunchedEffect(state.isConnected, state.permission.control, localViewOnly) {
        if (!state.isConnected || !state.permission.control || localViewOnly) {
            releaseLatchedModifiers()
            if (keyboardVisible) { surfaceViewRef?.hideSoftKeyboard(); keyboardVisible = false }
            if (!state.isConnected) showControlPanel = false
        }
    }

    // Keep screen on & enable transient immersive system bars while in remote session
    DisposableEffect(context) {
        val activity = context.findActivity()
        val window = activity?.window
        window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val insetsController = window?.let { WindowCompat.getInsetsController(it, it.decorView) }
        insetsController?.systemBarsBehavior =
            WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        insetsController?.hide(WindowInsetsCompat.Type.systemBars())

        onDispose {
            releaseLatchedModifiers()
            onReleaseAllInputs()
            onSurfaceViewAttached(null)
            window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            insetsController?.show(WindowInsetsCompat.Type.systemBars())
        }
    }

    BackHandler {
        when {
            showQuickKeys && hudExpanded -> { releaseLatchedModifiers(); showQuickKeys = false }
            showControlPanel -> showControlPanel = false
            keyboardVisible -> {
                surfaceViewRef?.hideSoftKeyboard()
                keyboardVisible = false
            }
            state.isActive -> showExitConfirm = true
            else -> onDisconnectAndExit()
        }
    }

    val effectiveControlEnabled = state.isConnected && state.permission.control && !localViewOnly

    Box(
        modifier = modifier
            .fillMaxSize()
            .background(Color.Black),
    ) {
        // 1. Fullscreen Hardware Video & Input Surface
        AndroidView(
            modifier = Modifier.fillMaxSize(),
            factory = { ctx ->
                RemoteSurfaceView(ctx).apply {
                    bind(controller)
                    onZoomChanged = { scale -> zoomScale = scale }
                    surfaceViewRef = this
                    onSurfaceViewAttached(this)
                }
            },
            update = { view ->
                view.bind(controller)
                view.setVideoSize(state.videoWidth, state.videoHeight)
                view.setTouchMode(state.touchMode)
                view.setControlEnabled(effectiveControlEnabled)
            },
            onRelease = { view ->
                view.onZoomChanged = null
                view.unbind()
                if (surfaceViewRef === view) {
                    surfaceViewRef = null
                    onSurfaceViewAttached(null)
                }
            },
        )

        // 2. Waiting for first decoded video frame pill (when connected but no frames yet)
        if (state.isConnected && (state.videoWidth <= 0 || state.videoHeight <= 0)) {
            Surface(
                modifier = Modifier.align(Alignment.Center),
                shape = MaterialTheme.shapes.large,
                color = extended.hudSurfaceElevated,
                border = BorderStroke(1.dp, extended.hudBorder),
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 18.dp, vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(18.dp),
                        strokeWidth = 2.dp,
                        color = MaterialTheme.colorScheme.secondary,
                    )
                    Text(
                        text = stringResource(R.string.waiting_video),
                        style = MaterialTheme.typography.bodyMedium,
                        color = extended.hudOnSurface,
                    )
                    TextButton(onClick = onRequestForceIdr) {
                        Text(stringResource(R.string.refresh), color = MaterialTheme.colorScheme.secondary)
                    }
                }
            }
        }

        // 3. Top Collapsible Floating HUD & Toolbar
        Column(
            modifier = Modifier
                .align(Alignment.TopCenter)
                .statusBarsPadding()
                .padding(horizontal = 12.dp, vertical = 8.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            if (!hudExpanded) {
                CollapsedHudPill(
                    state = state,
                    zoomScale = zoomScale,
                    onResetZoom = { surfaceViewRef?.resetZoom() },
                    onExpand = { hudExpanded = true },
                )
            } else {
                ExpandedHudToolbar(
                    state = state,
                    localViewOnly = localViewOnly,
                    keyboardVisible = keyboardVisible,
                    zoomScale = zoomScale,
                    onOpenPanel = { showControlPanel = true },
                    onToggleTouchMode = {
                        val next = if (state.touchMode == TouchInputMode.DIRECT_TOUCH) {
                            TouchInputMode.TOUCHPAD
                        } else {
                            TouchInputMode.DIRECT_TOUCH
                        }
                        onSetTouchMode(next)
                    },
                    onToggleKeyboard = {
                        if (keyboardVisible) {
                            surfaceViewRef?.hideSoftKeyboard()
                            keyboardVisible = false
                        } else {
                            surfaceViewRef?.showSoftKeyboard()
                            keyboardVisible = true
                        }
                    },
                    onResetZoom = { surfaceViewRef?.resetZoom() },
                    onCollapse = { releaseLatchedModifiers(); hudExpanded = false },
                )
            }
        }

        // 4. Bottom Horizontal Quick-Key Bar (only while connected & HUD expanded & control allowed)
        AnimatedVisibility(
            visible = hudExpanded && showQuickKeys && effectiveControlEnabled,
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .navigationBarsPadding()
                .imePadding()
                .padding(horizontal = 10.dp, vertical = 10.dp),
            enter = slideInVertically { it } + fadeIn(),
            exit = slideOutVertically { it } + fadeOut(),
        ) {
            QuickKeyBar(
                ctrlLatched = ctrlLatched,
                altLatched = altLatched,
                winLatched = winLatched,
                onTapKey = { hidCode ->
                    onSendKeyTap(hidCode)
                    releaseLatchedModifiers()
                },
                onToggleCtrl = {
                    ctrlLatched = !ctrlLatched
                    onSendKeyEvent(HidKeyMap.HID_LEFT_CTRL, ctrlLatched)
                },
                onToggleAlt = {
                    altLatched = !altLatched
                    onSendKeyEvent(HidKeyMap.HID_LEFT_ALT, altLatched)
                },
                onToggleWin = {
                    winLatched = !winLatched
                    onSendKeyEvent(HidKeyMap.HID_LEFT_META, winLatched)
                },
                onSendCombo = { combo ->
                    releaseLatchedModifiers()
                    onSendKeyCombo(combo)
                },
                onHideBar = { releaseLatchedModifiers(); showQuickKeys = false },
            )
        }

        // 5. Connecting / Authorizing / Failed / Closed Overlay States
        val showConnectingOverlay = state.connectionState == SessionStateEvent.STATE_CONNECTING ||
            state.connectionState == SessionStateEvent.STATE_AUTHORIZING
        val showEndedOverlay = state.connectionState == SessionStateEvent.STATE_FAILED ||
            state.connectionState == SessionStateEvent.STATE_CLOSED

        AnimatedVisibility(
            visible = showConnectingOverlay,
            modifier = Modifier.fillMaxSize(),
            enter = fadeIn(),
            exit = fadeOut(),
        ) {
            ConnectingOverlay(
                state = state,
                onCancel = onDisconnectAndExit,
            )
        }

        AnimatedVisibility(
            visible = showEndedOverlay,
            modifier = Modifier.fillMaxSize(),
            enter = fadeIn(),
            exit = fadeOut(),
        ) {
            SessionEndedOverlay(
                state = state,
                onReconnect = onReconnect,
                onExit = onDisconnectAndExit,
            )
        }
    }

    // Adaptive control panel (session actions and immediate quality changes)
    if (showControlPanel && state.isConnected) {
        SessionControlPanel(
            controlEnabled = effectiveControlEnabled,
            mayControl = state.permission.control,
            localViewOnly = localViewOnly,
            showKeys = showQuickKeys,
            onToggleKeys = {
                showQuickKeys = !showQuickKeys
                if (!showQuickKeys) releaseLatchedModifiers()
                showControlPanel = false
            },
            onToggleViewOnly = { localViewOnly = !localViewOnly },
            onKeyframe = onRequestForceIdr,
            onResetZoom = { surfaceViewRef?.resetZoom() },
            onDisconnect = { showControlPanel = false; showExitConfirm = true },
            selectedRes = requestedRes,
            selectedCodec = requestedCodec ?: state.codecName,
            selectedFps = requestedFps,
            onDismiss = { showControlPanel = false },
            onApply = { resolution, codec, fps ->
                if (resolution != null) requestedRes = resolution
                if (codec != null) requestedCodec = codec
                if (fps != null) requestedFps = fps
                onRequestQuality(resolution, codec, fps)
            },
        )
    }

    // Back-press Disconnect Confirmation
    if (showExitConfirm) {
        AlertDialog(
            onDismissRequest = { showExitConfirm = false },
            title = { Text(stringResource(R.string.disconnect_title)) },
            text = {
                Text(stringResource(R.string.disconnect_peer, state.peerLabel.ifBlank { state.peerDeviceId }))
            },
            confirmButton = {
                Button(
                    onClick = {
                        showExitConfirm = false
                        releaseLatchedModifiers()
                        onDisconnectAndExit()
                    },
                    colors = ButtonDefaults.buttonColors(
                        containerColor = extended.danger,
                        contentColor = Color.White,
                    ),
                ) {
                    Text(stringResource(R.string.disconnect))
                }
            },
            dismissButton = {
                TextButton(onClick = { showExitConfirm = false }) {
                    Text(stringResource(R.string.stay_connected))
                }
            },
        )
    }
}

private tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}
