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
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.CallEnd
import androidx.compose.material.icons.rounded.CenterFocusStrong
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.ExpandLess
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material.icons.rounded.Keyboard
import androidx.compose.material.icons.rounded.KeyboardHide
import androidx.compose.material.icons.rounded.MoreVert
import androidx.compose.material.icons.rounded.Mouse
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.TouchApp
import androidx.compose.material.icons.rounded.Tune
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material.icons.rounded.WifiOff
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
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
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import com.nyadesk.android.controller.RemoteSurfaceView
import com.nyadesk.android.core.ControllerSessionManager
import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.HidKeyMap
import com.nyadesk.android.core.SessionStateEvent
import com.nyadesk.android.core.TouchInputMode
import com.nyadesk.android.ui.theme.MonoTelemetry
import com.nyadesk.android.ui.theme.NyaDeskTheme
import java.util.Locale
import kotlin.math.roundToInt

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

    var hudExpanded by rememberSaveable { mutableStateOf(true) }
    var showQuickKeys by rememberSaveable { mutableStateOf(true) }
    var keyboardVisible by rememberSaveable { mutableStateOf(false) }
    var localViewOnly by rememberSaveable { mutableStateOf(false) }
    var showActionMenu by remember { mutableStateOf(false) }
    var showQualityDialog by remember { mutableStateOf(false) }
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
            showActionMenu -> showActionMenu = false
            showQualityDialog -> showQualityDialog = false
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
                        text = "Waiting for remote video stream...",
                        style = MaterialTheme.typography.bodyMedium,
                        color = extended.hudOnSurface,
                    )
                    TextButton(onClick = onRequestForceIdr) {
                        Text("Refresh", color = MaterialTheme.colorScheme.secondary)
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
                    showActionMenu = showActionMenu,
                    onToggleActionMenu = { showActionMenu = it },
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
                    onToggleQuickKeys = { showQuickKeys = !showQuickKeys },
                    onForceIdr = {
                        showActionMenu = false
                        onRequestForceIdr()
                    },
                    onOpenQualityDialog = {
                        showActionMenu = false
                        showQualityDialog = true
                    },
                    onToggleLocalViewOnly = {
                        showActionMenu = false
                        localViewOnly = !localViewOnly
                    },
                    onDisconnect = {
                        showActionMenu = false
                        releaseLatchedModifiers()
                        onDisconnectAndExit()
                    },
                    onCollapse = { hudExpanded = false },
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
                onHideBar = { showQuickKeys = false },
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

    // Quality & Codec Switch Dialog
    if (showQualityDialog) {
        QualitySwitchDialog(
            currentCodec = state.codecName,
            onDismiss = { showQualityDialog = false },
            onApply = { resolution, codec, fps ->
                showQualityDialog = false
                onRequestQuality(resolution, codec, fps)
            },
        )
    }

    // Back-press Disconnect Confirmation
    if (showExitConfirm) {
        AlertDialog(
            onDismissRequest = { showExitConfirm = false },
            title = { Text("Disconnect Session?") },
            text = {
                Text("End remote session with ${state.peerLabel.ifBlank { state.peerDeviceId }}?")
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
                    Text("Disconnect")
                }
            },
            dismissButton = {
                TextButton(onClick = { showExitConfirm = false }) {
                    Text("Stay Connected")
                }
            },
        )
    }
}

@Composable
private fun CollapsedHudPill(
    state: ControllerSessionState,
    zoomScale: Float,
    onResetZoom: () -> Unit,
    onExpand: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    val signalColor = rttSignalColor(state.rttMs, state.isConnected)
    val rttText = if (state.rttMs > 0.0) "${state.rttMs.roundToInt()}ms" else "--ms"

    Surface(
        shape = RoundedCornerShape(999.dp),
        color = extended.hudSurface,
        border = BorderStroke(1.dp, extended.hudBorder),
    ) {
        Row(
            modifier = Modifier
                .clickable(onClick = onExpand)
                .padding(horizontal = 12.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Box(
                modifier = Modifier
                    .size(8.dp)
                    .clip(CircleShape)
                    .background(signalColor),
            )
            Text(
                text = "$rttText · ${state.transport.uppercase()}",
                style = MonoTelemetry,
                color = extended.hudOnSurface,
            )
            if (zoomScale > 1.05f) {
                Text(
                    text = "${String.format(Locale.US, "%.1f", zoomScale)}x",
                    style = MonoTelemetry,
                    color = MaterialTheme.colorScheme.secondary,
                    modifier = Modifier
                        .clip(RoundedCornerShape(6.dp))
                        .clickable(onClick = onResetZoom)
                        .padding(horizontal = 4.dp, vertical = 1.dp),
                )
            }
            Icon(
                imageVector = Icons.Rounded.ExpandMore,
                contentDescription = "Expand toolbar",
                tint = extended.hudOnSurfaceMuted,
                modifier = Modifier.size(18.dp),
            )
        }
    }
}

@Composable
private fun ExpandedHudToolbar(
    state: ControllerSessionState,
    localViewOnly: Boolean,
    keyboardVisible: Boolean,
    zoomScale: Float,
    showActionMenu: Boolean,
    onToggleActionMenu: (Boolean) -> Unit,
    onToggleTouchMode: () -> Unit,
    onToggleKeyboard: () -> Unit,
    onResetZoom: () -> Unit,
    onToggleQuickKeys: () -> Unit,
    onForceIdr: () -> Unit,
    onOpenQualityDialog: () -> Unit,
    onToggleLocalViewOnly: () -> Unit,
    onDisconnect: () -> Unit,
    onCollapse: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    val signalColor = rttSignalColor(state.rttMs, state.isConnected)
    val rttLabel = if (state.rttMs > 0.0) "${state.rttMs.roundToInt()}ms" else "--ms"
    val resLabel = if (state.videoWidth > 0 && state.videoHeight > 0) {
        "${state.videoWidth}×${state.videoHeight}"
    } else {
        "—"
    }
    val fpsLabel = if (state.decodeFps > 0.5f) "${state.decodeFps.roundToInt()}fps" else ""
    val isTouchpad = state.touchMode == TouchInputMode.TOUCHPAD

    Surface(
        shape = RoundedCornerShape(18.dp),
        color = extended.hudSurface,
        border = BorderStroke(1.dp, extended.hudBorder),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            // Connection Telemetry Badge
            Row(
                modifier = Modifier.padding(start = 4.dp, end = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(7.dp),
            ) {
                Box(
                    modifier = Modifier
                        .size(8.dp)
                        .clip(CircleShape)
                        .background(signalColor),
                )
                Column {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp),
                    ) {
                        Text(
                            text = rttLabel,
                            style = MonoTelemetry,
                            color = extended.hudOnSurface,
                        )
                        Text(
                            text = state.transport.uppercase(),
                            style = MonoTelemetry.copy(fontSize = 10.sp),
                            color = if (state.transport.equals(SessionStateEvent.TRANSPORT_RELAY, true)) {
                                extended.warning
                            } else {
                                MaterialTheme.colorScheme.secondary
                            },
                        )
                    }
                    val meta = listOfNotNull(
                        resLabel,
                        state.codecName.ifBlank { null },
                        fpsLabel.ifBlank { null },
                    ).joinToString(" · ")
                    Text(
                        text = meta,
                        style = MonoTelemetry.copy(fontSize = 10.sp),
                        color = extended.hudOnSurfaceMuted,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            // Touch vs Trackpad Toggle
            HudIconPillButton(
                active = isTouchpad,
                onClick = onToggleTouchMode,
                contentDescription = if (isTouchpad) "Switch to Direct Touch" else "Switch to Trackpad",
            ) {
                Icon(
                    imageVector = if (isTouchpad) Icons.Rounded.Mouse else Icons.Rounded.TouchApp,
                    contentDescription = null,
                    modifier = Modifier.size(18.dp),
                )
            }

            // Virtual Keyboard Toggle
            HudIconPillButton(
                active = keyboardVisible,
                onClick = onToggleKeyboard,
                contentDescription = if (keyboardVisible) "Hide keyboard" else "Show keyboard",
            ) {
                Icon(
                    imageVector = if (keyboardVisible) Icons.Rounded.KeyboardHide else Icons.Rounded.Keyboard,
                    contentDescription = null,
                    modifier = Modifier.size(18.dp),
                )
            }

            // Reset Zoom button (only when zoomed)
            if (zoomScale > 1.05f) {
                HudIconPillButton(
                    active = true,
                    onClick = onResetZoom,
                    contentDescription = "Reset zoom",
                ) {
                    Icon(
                        imageVector = Icons.Rounded.CenterFocusStrong,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp),
                    )
                }
            }

            // Overflow Action Menu
            Box {
                HudIconPillButton(
                    active = showActionMenu,
                    onClick = { onToggleActionMenu(!showActionMenu) },
                    contentDescription = "Session actions",
                ) {
                    Icon(
                        imageVector = Icons.Rounded.MoreVert,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp),
                    )
                }

                DropdownMenu(
                    expanded = showActionMenu,
                    onDismissRequest = { onToggleActionMenu(false) },
                ) {
                    DropdownMenuItem(
                        text = { Text("Force Keyframe (IDR)") },
                        leadingIcon = { Icon(Icons.Rounded.Refresh, contentDescription = null) },
                        onClick = onForceIdr,
                    )
                    DropdownMenuItem(
                        text = { Text("Resolution & Codec") },
                        leadingIcon = { Icon(Icons.Rounded.Tune, contentDescription = null) },
                        onClick = onOpenQualityDialog,
                    )
                    DropdownMenuItem(
                        text = { Text("Reset Zoom") },
                        leadingIcon = { Icon(Icons.Rounded.CenterFocusStrong, contentDescription = null) },
                        onClick = {
                            onToggleActionMenu(false)
                            onResetZoom()
                        },
                    )
                    DropdownMenuItem(
                        text = { Text("Toggle Quick-Key Bar") },
                        leadingIcon = { Icon(Icons.Rounded.Keyboard, contentDescription = null) },
                        onClick = {
                            onToggleActionMenu(false)
                            onToggleQuickKeys()
                        },
                    )
                    if (state.permission.control) {
                        DropdownMenuItem(
                            text = { Text(if (localViewOnly) "Resume Control" else "Pause Input (View Only)") },
                            leadingIcon = { Icon(Icons.Rounded.Visibility, contentDescription = null) },
                            onClick = onToggleLocalViewOnly,
                        )
                    }
                    HorizontalDivider()
                    DropdownMenuItem(
                        text = {
                            Text(
                                text = "Disconnect",
                                color = extended.danger,
                                fontWeight = FontWeight.SemiBold,
                            )
                        },
                        leadingIcon = {
                            Icon(
                                imageVector = Icons.Rounded.CallEnd,
                                contentDescription = null,
                                tint = extended.danger,
                            )
                        },
                        onClick = onDisconnect,
                    )
                }
            }

            // Collapse HUD button
            IconButton(
                onClick = onCollapse,
                modifier = Modifier.size(34.dp),
            ) {
                Icon(
                    imageVector = Icons.Rounded.ExpandLess,
                    contentDescription = "Collapse toolbar",
                    tint = extended.hudOnSurfaceMuted,
                    modifier = Modifier.size(18.dp),
                )
            }
        }
    }
}

@Composable
private fun HudIconPillButton(
    active: Boolean,
    onClick: () -> Unit,
    contentDescription: String,
    content: @Composable () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(10.dp),
        color = if (active) MaterialTheme.colorScheme.primary else Color.White.copy(alpha = 0.09f),
        contentColor = if (active) MaterialTheme.colorScheme.onPrimary else extended.hudOnSurface,
        modifier = Modifier.size(34.dp),
    ) {
        Box(contentAlignment = Alignment.Center) {
            content()
        }
    }
}

@Composable
private fun QuickKeyBar(
    ctrlLatched: Boolean,
    altLatched: Boolean,
    winLatched: Boolean,
    onTapKey: (Int) -> Unit,
    onToggleCtrl: () -> Unit,
    onToggleAlt: () -> Unit,
    onToggleWin: () -> Unit,
    onSendCombo: (List<Int>) -> Unit,
    onHideBar: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors

    Surface(
        shape = RoundedCornerShape(14.dp),
        color = extended.hudSurface,
        border = BorderStroke(1.dp, extended.hudBorder),
    ) {
        LazyRow(
            contentPadding = PaddingValues(horizontal = 8.dp, vertical = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            item(key = "key_esc") {
                QuickKeyChip(label = "Esc", active = false) { onTapKey(HidKeyMap.HID_ESC) }
            }
            item(key = "key_tab") {
                QuickKeyChip(label = "Tab", active = false) { onTapKey(HidKeyMap.HID_TAB) }
            }
            item(key = "key_ctrl") {
                QuickKeyChip(label = "Ctrl", active = ctrlLatched, onClick = onToggleCtrl)
            }
            item(key = "key_alt") {
                QuickKeyChip(label = "Alt", active = altLatched, onClick = onToggleAlt)
            }
            item(key = "key_win") {
                QuickKeyChip(label = "Win", active = winLatched, onClick = onToggleWin)
            }
            item(key = "key_del") {
                QuickKeyChip(label = "Del", active = false) { onTapKey(HidKeyMap.HID_DELETE) }
            }
            item(key = "key_cad") {
                QuickKeyChip(
                    label = "Ctrl+Alt+Del",
                    active = false,
                    accent = true,
                ) {
                    onSendCombo(
                        listOf(
                            HidKeyMap.HID_LEFT_CTRL,
                            HidKeyMap.HID_LEFT_ALT,
                            HidKeyMap.HID_DELETE,
                        )
                    )
                }
            }
            item(key = "key_alt_tab") {
                QuickKeyChip(label = "Alt+Tab", active = false) {
                    onSendCombo(listOf(HidKeyMap.HID_LEFT_ALT, HidKeyMap.HID_TAB))
                }
            }
            item(key = "key_alt_f4") {
                QuickKeyChip(label = "Alt+F4", active = false) {
                    onSendCombo(listOf(HidKeyMap.HID_LEFT_ALT, HidKeyMap.HID_F4))
                }
            }
            item(key = "key_hide") {
                IconButton(
                    onClick = onHideBar,
                    modifier = Modifier.size(30.dp),
                ) {
                    Icon(
                        imageVector = Icons.Rounded.Close,
                        contentDescription = "Hide quick keys",
                        tint = extended.hudOnSurfaceMuted,
                        modifier = Modifier.size(16.dp),
                    )
                }
            }
        }
    }
}

@Composable
private fun QuickKeyChip(
    label: String,
    active: Boolean,
    accent: Boolean = false,
    onClick: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    val bg = when {
        active -> MaterialTheme.colorScheme.primary
        accent -> extended.danger.copy(alpha = 0.25f)
        else -> Color.White.copy(alpha = 0.10f)
    }
    val fg = when {
        active -> MaterialTheme.colorScheme.onPrimary
        accent -> Color(0xFFFCA5A5)
        else -> extended.hudOnSurface
    }

    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(8.dp),
        color = bg,
        contentColor = fg,
        border = if (active) null else BorderStroke(1.dp, Color.White.copy(alpha = 0.12f)),
    ) {
        Text(
            text = label,
            modifier = Modifier.padding(horizontal = 11.dp, vertical = 6.dp),
            style = MonoTelemetry.copy(fontSize = 12.sp),
            color = fg,
        )
    }
}

@Composable
private fun ConnectingOverlay(
    state: ControllerSessionState,
    onCancel: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black.copy(alpha = 0.72f)),
        contentAlignment = Alignment.Center,
    ) {
        Surface(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 32.dp),
            shape = MaterialTheme.shapes.extraLarge,
            color = extended.hudSurfaceElevated,
            border = BorderStroke(1.dp, extended.hudBorder),
        ) {
            Column(
                modifier = Modifier.padding(24.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(14.dp),
            ) {
                CircularProgressIndicator(
                    color = MaterialTheme.colorScheme.secondary,
                    strokeWidth = 3.dp,
                )
                Text(
                    text = if (state.connectionState == SessionStateEvent.STATE_AUTHORIZING) {
                        "Authorizing Session..."
                    } else {
                        "Connecting to Remote Device..."
                    },
                    style = MaterialTheme.typography.titleMedium,
                    color = extended.hudOnSurface,
                )
                val target = state.peerLabel.ifBlank { state.peerDeviceId }
                if (target.isNotBlank()) {
                    Text(
                        text = target,
                        style = MonoTelemetry.copy(fontSize = 14.sp),
                        color = extended.hudOnSurfaceMuted,
                    )
                }
                Spacer(modifier = Modifier.height(4.dp))
                OutlinedButton(
                    onClick = onCancel,
                    shape = MaterialTheme.shapes.small,
                    border = BorderStroke(1.dp, extended.hudBorder),
                ) {
                    Text("Cancel", color = extended.hudOnSurface)
                }
            }
        }
    }
}

@Composable
private fun SessionEndedOverlay(
    state: ControllerSessionState,
    onReconnect: () -> Unit,
    onExit: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    val isFailed = state.connectionState == SessionStateEvent.STATE_FAILED

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black.copy(alpha = 0.78f)),
        contentAlignment = Alignment.Center,
    ) {
        Surface(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 28.dp),
            shape = MaterialTheme.shapes.extraLarge,
            color = extended.hudSurfaceElevated,
            border = BorderStroke(1.dp, extended.hudBorder),
        ) {
            Column(
                modifier = Modifier.padding(24.dp),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Surface(
                    shape = CircleShape,
                    color = extended.danger.copy(alpha = 0.18f),
                ) {
                    Icon(
                        imageVector = Icons.Rounded.WifiOff,
                        contentDescription = null,
                        tint = extended.danger,
                        modifier = Modifier.padding(14.dp).size(28.dp),
                    )
                }
                Text(
                    text = if (isFailed) "Connection Lost" else "Session Closed",
                    style = MaterialTheme.typography.titleLarge,
                    color = extended.hudOnSurface,
                )
                Text(
                    text = state.errorMessage?.takeIf { it.isNotBlank() }
                        ?: "The remote host ended the session or the network connection dropped.",
                    style = MaterialTheme.typography.bodyMedium,
                    color = extended.hudOnSurfaceMuted,
                )
                Spacer(modifier = Modifier.height(6.dp))
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    OutlinedButton(
                        onClick = onExit,
                        modifier = Modifier.weight(1f),
                        shape = MaterialTheme.shapes.small,
                        border = BorderStroke(1.dp, extended.hudBorder),
                    ) {
                        Text("Home", color = extended.hudOnSurface)
                    }
                    Button(
                        onClick = onReconnect,
                        modifier = Modifier.weight(1f),
                        shape = MaterialTheme.shapes.small,
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Refresh,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp),
                        )
                        Spacer(modifier = Modifier.width(6.dp))
                        Text("Reconnect")
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun QualitySwitchDialog(
    currentCodec: String,
    onDismiss: () -> Unit,
    onApply: (resolution: String?, codec: String?, fps: Int?) -> Unit,
) {
    var selectedRes by remember { mutableStateOf("auto") }
    var selectedCodec by remember {
        mutableStateOf(if (currentCodec.contains("265", true) || currentCodec.contains("HEVC", true)) "hevc" else "h264")
    }
    var selectedFps by remember { mutableStateOf(60) }

    val resolutions = listOf("auto" to "Auto", "native" to "Native", "1080p" to "1080p", "720p" to "720p", "540p" to "540p")
    val fpsOptions = listOf(30, 60, 90, 120)

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Stream Quality & Codec") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("Resolution", style = MaterialTheme.typography.titleSmall)
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        resolutions.forEach { (key, label) ->
                            FilterChip(
                                selected = selectedRes == key,
                                onClick = { selectedRes = key },
                                label = { Text(label) },
                            )
                        }
                    }
                }

                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("Codec", style = MaterialTheme.typography.titleSmall)
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        FilterChip(
                            selected = selectedCodec == "h264",
                            onClick = { selectedCodec = "h264" },
                            label = { Text("H.264") },
                        )
                        FilterChip(
                            selected = selectedCodec == "hevc",
                            onClick = { selectedCodec = "hevc" },
                            label = { Text("H.265 (HEVC)") },
                        )
                    }
                }

                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("Frame Rate", style = MaterialTheme.typography.titleSmall)
                    FlowRow(
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        fpsOptions.forEach { fps ->
                            FilterChip(
                                selected = selectedFps == fps,
                                onClick = { selectedFps = fps },
                                label = { Text("${fps}fps") },
                            )
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(onClick = { onApply(selectedRes, selectedCodec, selectedFps) }) {
                Text("Apply")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("Cancel")
            }
        },
    )
}

@Composable
private fun rttSignalColor(rttMs: Double, connected: Boolean): Color {
    val extended = NyaDeskTheme.extendedColors
    return when {
        !connected -> extended.danger
        rttMs <= 0.0 -> MaterialTheme.colorScheme.secondary
        rttMs < 60.0 -> extended.online
        rttMs < 120.0 -> extended.warning
        else -> extended.danger
    }
}

private tailrec fun Context.findActivity(): Activity? = when (this) {
    is Activity -> this
    is ContextWrapper -> baseContext.findActivity()
    else -> null
}
