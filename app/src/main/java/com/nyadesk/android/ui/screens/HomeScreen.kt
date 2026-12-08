package com.nyadesk.android.ui.screens

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ScreenShare
import androidx.compose.material.icons.rounded.AccessibilityNew
import androidx.compose.material.icons.rounded.Bolt
import androidx.compose.material.icons.rounded.Cast
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Computer
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.DeleteOutline
import androidx.compose.material.icons.rounded.History
import androidx.compose.material.icons.rounded.Key
import androidx.compose.material.icons.rounded.Lock
import androidx.compose.material.icons.rounded.PlayArrow
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material.icons.rounded.TouchApp
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material.icons.rounded.VisibilityOff
import androidx.compose.material.icons.rounded.WarningAmber
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nyadesk.android.core.ActiveHostViewer
import com.nyadesk.android.core.ConnectRequest
import com.nyadesk.android.ui.theme.MonoCodeLarge
import com.nyadesk.android.ui.theme.MonoTelemetry
import com.nyadesk.android.ui.theme.NyaDeskTheme
import com.nyadesk.android.ui.viewmodel.NyaDeskUiState
import com.nyadesk.android.ui.viewmodel.RecentDevice
import com.nyadesk.android.ui.viewmodel.TargetInputKind
import com.nyadesk.android.ui.viewmodel.formatCountdown
import com.nyadesk.android.ui.viewmodel.formatDeviceId
import com.nyadesk.android.ui.viewmodel.formatPairingCode
import java.util.Locale

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun HomeScreen(
    uiState: NyaDeskUiState,
    onOpenSettings: () -> Unit,
    onRefreshDeviceInfo: () -> Unit,
    onTargetInputChanged: (String) -> Unit,
    onPasswordChanged: (String) -> Unit,
    onViewOnlyChanged: (Boolean) -> Unit,
    onConnectClicked: () -> Unit,
    onCancelConnectClicked: () -> Unit,
    onSelectRecent: (RecentDevice) -> Unit,
    onConnectRecent: (RecentDevice) -> Unit,
    onRemoveRecent: (String) -> Unit,
    onClearRecents: () -> Unit,
    onToggleHostMode: (Boolean) -> Unit,
    onRefreshPairingCode: () -> Unit,
    onRequestMediaProjection: () -> Unit,
    onOpenAccessibilitySettings: () -> Unit,
    onKickHostViewer: (String) -> Unit,
    onCopiedFeedback: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val clipboard = LocalClipboardManager.current
    val extended = NyaDeskTheme.extendedColors

    Scaffold(
        modifier = modifier.fillMaxSize(),
        containerColor = MaterialTheme.colorScheme.background,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = MaterialTheme.colorScheme.background,
                ),
                title = {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        Box(
                            modifier = Modifier
                                .size(34.dp)
                                .clip(RoundedCornerShape(10.dp))
                                .background(MaterialTheme.colorScheme.primary),
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(
                                imageVector = Icons.Rounded.Computer,
                                contentDescription = null,
                                tint = MaterialTheme.colorScheme.onPrimary,
                                modifier = Modifier.size(20.dp),
                            )
                        }
                        Column {
                            Text(
                                text = "NyaDesk",
                                style = MaterialTheme.typography.titleLarge,
                                color = MaterialTheme.colorScheme.onBackground,
                            )
                            Text(
                                text = uiState.deviceInfo.name.ifBlank { "Android Remote Desktop" },
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                },
                actions = {
                    StatusDotPill(
                        online = uiState.serverOnline,
                        engineRunning = uiState.engineRunning,
                    )
                    IconButton(onClick = onOpenSettings) {
                        Icon(
                            imageVector = Icons.Rounded.Settings,
                            contentDescription = "Settings",
                            tint = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                },
            )
        },
    ) { innerPadding ->
        LazyColumn(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            // Active Host Viewers Banner (shown whenever this device is actively being controlled)
            if (uiState.hostState.activeViewers.isNotEmpty()) {
                item(key = "active_viewers_banner") {
                    ActiveHostViewersBanner(
                        viewers = uiState.hostState.activeViewers,
                        onKickViewer = onKickHostViewer,
                    )
                }
            }

            // 1. Connection Status & Local Identity Banner
            item(key = "status_banner") {
                ConnectionStatusBanner(
                    uiState = uiState,
                    onRefresh = onRefreshDeviceInfo,
                    onCopyDeviceId = {
                        val raw = uiState.deviceInfo.deviceId.trim()
                        if (raw.isNotEmpty()) {
                            clipboard.setText(AnnotatedString(raw))
                            onCopiedFeedback("Device ID")
                        }
                    },
                    onCopyShareInfo = {
                        val parts = buildList {
                            val id = uiState.deviceInfo.deviceId.trim()
                            if (id.isNotEmpty()) add("Device ID: $id")
                            val code = uiState.pairingCode.trim()
                            if (code.isNotEmpty()) add("Pairing Code: $code")
                        }
                        if (parts.isNotEmpty()) {
                            clipboard.setText(AnnotatedString(parts.joinToString("\n")))
                            onCopiedFeedback("Connection info")
                        }
                    },
                )
            }

            // 2. Control Remote Device Card
            item(key = "control_remote_card") {
                ControlRemoteCard(
                    uiState = uiState,
                    onTargetInputChanged = onTargetInputChanged,
                    onPasswordChanged = onPasswordChanged,
                    onViewOnlyChanged = onViewOnlyChanged,
                    onConnectClicked = onConnectClicked,
                    onCancelConnectClicked = onCancelConnectClicked,
                    onSelectRecent = onSelectRecent,
                    onConnectRecent = onConnectRecent,
                    onRemoveRecent = onRemoveRecent,
                    onClearRecents = onClearRecents,
                )
            }

            // 3. Allow Remote Control (Host Mode) Card
            item(key = "host_control_card") {
                AllowRemoteControlCard(
                    uiState = uiState,
                    onToggleHostMode = onToggleHostMode,
                    onRefreshPairingCode = onRefreshPairingCode,
                    onCopyPairingCode = {
                        val code = uiState.pairingCode.trim()
                        if (code.isNotEmpty()) {
                            clipboard.setText(AnnotatedString(code))
                            onCopiedFeedback("Pairing code")
                        }
                    },
                    onRequestMediaProjection = onRequestMediaProjection,
                    onOpenAccessibilitySettings = onOpenAccessibilitySettings,
                )
            }

            item(key = "bottom_spacer") {
                Spacer(modifier = Modifier.height(12.dp))
            }
        }
    }
}

@Composable
private fun StatusDotPill(
    online: Boolean,
    engineRunning: Boolean,
) {
    val extended = NyaDeskTheme.extendedColors
    val (label, fg, bg) = when {
        online -> Triple("Online", extended.online, extended.onlineContainer)
        engineRunning -> Triple("Connecting", extended.warning, extended.warningContainer)
        else -> Triple("Offline", extended.danger, extended.dangerContainer)
    }

    Surface(
        color = bg,
        shape = RoundedCornerShape(999.dp),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Box(
                modifier = Modifier
                    .size(7.dp)
                    .clip(CircleShape)
                    .background(fg),
            )
            Text(
                text = label,
                style = MaterialTheme.typography.labelSmall,
                color = fg,
                fontWeight = FontWeight.SemiBold,
            )
        }
    }
}

@Composable
private fun ActiveHostViewersBanner(
    viewers: List<ActiveHostViewer>,
    onKickViewer: (String) -> Unit,
) {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.primary,
        contentColor = MaterialTheme.colorScheme.onPrimary,
    ) {
        Column(
            modifier = Modifier.padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Icon(
                    imageVector = Icons.AutoMirrored.Rounded.ScreenShare,
                    contentDescription = null,
                    modifier = Modifier.size(18.dp),
                )
                Text(
                    text = if (viewers.size == 1) "This device is being remotely shared"
                    else "${viewers.size} active remote viewers",
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                )
            }
            viewers.forEach { viewer ->
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(10.dp))
                        .background(Color.White.copy(alpha = 0.14f))
                        .padding(horizontal = 12.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = viewer.peerName.ifBlank { formatDeviceId(viewer.peerDeviceId) },
                            style = MaterialTheme.typography.bodyMedium,
                            fontWeight = FontWeight.SemiBold,
                            color = MaterialTheme.colorScheme.onPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        val modeLabel = if (viewer.permission.control) "Full Control" else "View Only"
                        val rtt = if (viewer.rttMs > 0.0) " · ${viewer.rttMs.toInt()}ms" else ""
                        Text(
                            text = "$modeLabel · ${viewer.transport.uppercase()}$rtt",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onPrimary.copy(alpha = 0.85f),
                        )
                    }
                    TextButton(
                        onClick = { onKickViewer(viewer.sessionId) },
                        colors = ButtonDefaults.textButtonColors(
                            contentColor = MaterialTheme.colorScheme.onPrimary,
                        ),
                    ) {
                        Text("Stop", fontWeight = FontWeight.Bold)
                    }
                }
            }
        }
    }
}

@Composable
private fun ConnectionStatusBanner(
    uiState: NyaDeskUiState,
    onRefresh: () -> Unit,
    onCopyDeviceId: () -> Unit,
    onCopyShareInfo: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    val hasDeviceId = uiState.deviceInfo.deviceId.isNotBlank()

    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.surface,
        border = BorderStroke(1.dp, extended.cardBorder),
    ) {
        Column(
            modifier = Modifier.padding(18.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = "THIS DEVICE ID",
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Spacer(modifier = Modifier.height(4.dp))
                    Text(
                        text = uiState.formattedDeviceId,
                        style = MonoCodeLarge,
                        color = if (hasDeviceId) MaterialTheme.colorScheme.onSurface
                        else MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    IconButton(
                        onClick = onCopyDeviceId,
                        enabled = hasDeviceId,
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.ContentCopy,
                            contentDescription = "Copy Device ID",
                            tint = if (hasDeviceId) MaterialTheme.colorScheme.primary
                            else MaterialTheme.colorScheme.outline,
                        )
                    }
                    IconButton(
                        onClick = onCopyShareInfo,
                        enabled = hasDeviceId,
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Share,
                            contentDescription = "Copy Share Details",
                            tint = if (hasDeviceId) MaterialTheme.colorScheme.onSurfaceVariant
                            else MaterialTheme.colorScheme.outline,
                        )
                    }
                }
            }

            HorizontalDivider(color = extended.cardBorder)

            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    val serverDisplay = uiState.deviceInfo.serverUrl.ifBlank { "Signaling server not configured" }
                    Text(
                        text = serverDisplay,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (!uiState.statusError.isNullOrBlank() && !uiState.serverOnline) {
                        Spacer(modifier = Modifier.height(2.dp))
                        Text(
                            text = uiState.statusError,
                            style = MaterialTheme.typography.bodySmall,
                            color = extended.danger,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                IconButton(
                    onClick = onRefresh,
                    modifier = Modifier.size(34.dp),
                ) {
                    Icon(
                        imageVector = Icons.Rounded.Refresh,
                        contentDescription = "Refresh status",
                        tint = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.size(18.dp),
                    )
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ControlRemoteCard(
    uiState: NyaDeskUiState,
    onTargetInputChanged: (String) -> Unit,
    onPasswordChanged: (String) -> Unit,
    onViewOnlyChanged: (Boolean) -> Unit,
    onConnectClicked: () -> Unit,
    onCancelConnectClicked: () -> Unit,
    onSelectRecent: (RecentDevice) -> Unit,
    onConnectRecent: (RecentDevice) -> Unit,
    onRemoveRecent: (String) -> Unit,
    onClearRecents: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    var showPasswordField by rememberSaveable { mutableStateOf(false) }
    var passwordVisible by rememberSaveable { mutableStateOf(false) }

    val inputKind = uiState.targetInputKind
    val canSubmit = inputKind == TargetInputKind.DEVICE_ID || inputKind == TargetInputKind.PAIRING_CODE

    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.surface,
        border = BorderStroke(1.dp, extended.cardBorder),
    ) {
        Column(
            modifier = Modifier.padding(18.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Surface(
                    shape = RoundedCornerShape(10.dp),
                    color = MaterialTheme.colorScheme.primaryContainer,
                ) {
                    Icon(
                        imageVector = Icons.Rounded.Bolt,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.onPrimaryContainer,
                        modifier = Modifier.padding(8.dp).size(18.dp),
                    )
                }
                Column {
                    Text(
                        text = "Control Remote Device",
                        style = MaterialTheme.typography.titleMedium,
                        color = MaterialTheme.colorScheme.onSurface,
                    )
                    Text(
                        text = "Enter a 9-char Device ID or 6-digit Pairing Code",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }

            // Device ID / Pairing Code input
            OutlinedTextField(
                value = uiState.connectTargetInput,
                onValueChange = onTargetInputChanged,
                modifier = Modifier.fillMaxWidth(),
                enabled = !uiState.isConnecting,
                singleLine = true,
                label = { Text("Device ID or Pairing Code") },
                placeholder = { Text("e.g. ABC DEF GHI or 123456") },
                textStyle = MonoTelemetry.copy(fontSize = 15.sp),
                trailingIcon = {
                    if (uiState.connectTargetInput.isNotEmpty() && !uiState.isConnecting) {
                        IconButton(onClick = { onTargetInputChanged("") }) {
                            Icon(Icons.Rounded.Close, contentDescription = "Clear")
                        }
                    }
                },
                supportingText = {
                    val (hint, color) = when (inputKind) {
                        TargetInputKind.EMPTY -> "Auto-detects 6-digit pairing codes and 9-character device IDs" to MaterialTheme.colorScheme.onSurfaceVariant
                        TargetInputKind.PAIRING_CODE -> "Detected: 6-digit Pairing Code" to MaterialTheme.colorScheme.secondary
                        TargetInputKind.DEVICE_ID -> "Detected: 9-character Device ID" to MaterialTheme.colorScheme.primary
                        TargetInputKind.INVALID -> "Enter 6 digits or 9 valid Base32 characters" to extended.warning
                    }
                    Text(text = hint, color = color, style = MaterialTheme.typography.bodySmall)
                },
                keyboardOptions = KeyboardOptions(
                    capitalization = KeyboardCapitalization.Characters,
                    autoCorrectEnabled = false,
                    imeAction = ImeAction.Go,
                ),
                keyboardActions = KeyboardActions(
                    onGo = {
                        if (canSubmit && !uiState.isConnecting) onConnectClicked()
                    },
                ),
                shape = MaterialTheme.shapes.small,
            )

            // Optional Password toggle & field
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                TextButton(
                    onClick = { showPasswordField = !showPasswordField },
                    contentPadding = PaddingValues(horizontal = 4.dp, vertical = 2.dp),
                ) {
                    Icon(
                        imageVector = Icons.Rounded.Lock,
                        contentDescription = null,
                        modifier = Modifier.size(16.dp),
                    )
                    Spacer(modifier = Modifier.width(6.dp))
                    Text(
                        text = if (showPasswordField) "Hide Password" else "Add Optional Password",
                        style = MaterialTheme.typography.labelMedium,
                    )
                }
            }

            AnimatedVisibility(
                visible = showPasswordField || uiState.connectPassword.isNotEmpty(),
                enter = expandVertically() + fadeIn(),
                exit = shrinkVertically() + fadeOut(),
            ) {
                OutlinedTextField(
                    value = uiState.connectPassword,
                    onValueChange = onPasswordChanged,
                    modifier = Modifier.fillMaxWidth(),
                    enabled = !uiState.isConnecting,
                    singleLine = true,
                    label = { Text("Session Password (Optional)") },
                    visualTransformation = if (passwordVisible) VisualTransformation.None else PasswordVisualTransformation(),
                    keyboardOptions = KeyboardOptions(
                        keyboardType = KeyboardType.Password,
                        imeAction = ImeAction.Done,
                    ),
                    trailingIcon = {
                        IconButton(onClick = { passwordVisible = !passwordVisible }) {
                            Icon(
                                imageVector = if (passwordVisible) Icons.Rounded.VisibilityOff else Icons.Rounded.Visibility,
                                contentDescription = if (passwordVisible) "Hide password" else "Show password",
                            )
                        }
                    },
                    shape = MaterialTheme.shapes.small,
                )
            }

            // View-only vs Full-Control Segmented Toggle
            SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                SegmentedButton(
                    selected = !uiState.connectViewOnly,
                    onClick = { onViewOnlyChanged(false) },
                    enabled = !uiState.isConnecting,
                    shape = SegmentedButtonDefaults.itemShape(index = 0, count = 2),
                    icon = {
                        Icon(
                            imageVector = Icons.Rounded.TouchApp,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp),
                        )
                    },
                ) {
                    Text("Full Control")
                }
                SegmentedButton(
                    selected = uiState.connectViewOnly,
                    onClick = { onViewOnlyChanged(true) },
                    enabled = !uiState.isConnecting,
                    shape = SegmentedButtonDefaults.itemShape(index = 1, count = 2),
                    icon = {
                        Icon(
                            imageVector = Icons.Rounded.Visibility,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp),
                        )
                    },
                ) {
                    Text("View Only")
                }
            }

            // Connect / Cancel CTA
            if (uiState.isConnecting) {
                Button(
                    onClick = onCancelConnectClicked,
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(48.dp),
                    shape = MaterialTheme.shapes.small,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = extended.danger,
                        contentColor = Color.White,
                    ),
                ) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(18.dp),
                        strokeWidth = 2.dp,
                        color = Color.White,
                    )
                    Spacer(modifier = Modifier.width(10.dp))
                    Text("Connecting... Tap to Cancel")
                }
            } else {
                Button(
                    onClick = onConnectClicked,
                    enabled = canSubmit,
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(48.dp),
                    shape = MaterialTheme.shapes.small,
                ) {
                    Icon(
                        imageVector = Icons.Rounded.PlayArrow,
                        contentDescription = null,
                        modifier = Modifier.size(20.dp),
                    )
                    Spacer(modifier = Modifier.width(6.dp))
                    Text(
                        text = if (inputKind == TargetInputKind.PAIRING_CODE) "Join with Pairing Code"
                        else "Connect",
                    )
                }
            }

            // Recent Devices section
            if (uiState.recentDevices.isNotEmpty()) {
                HorizontalDivider(color = extended.cardBorder)
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            Icon(
                                imageVector = Icons.Rounded.History,
                                contentDescription = null,
                                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                modifier = Modifier.size(16.dp),
                            )
                            Text(
                                text = "Recent Devices",
                                style = MaterialTheme.typography.titleSmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                        TextButton(
                            onClick = onClearRecents,
                            contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp),
                        ) {
                            Icon(
                                imageVector = Icons.Rounded.DeleteOutline,
                                contentDescription = null,
                                modifier = Modifier.size(15.dp),
                            )
                            Spacer(modifier = Modifier.width(4.dp))
                            Text("Clear", style = MaterialTheme.typography.labelMedium)
                        }
                    }

                    uiState.recentDevices.forEach { recent ->
                        RecentDeviceRow(
                            device = recent,
                            enabled = !uiState.isConnecting,
                            onSelect = { onSelectRecent(recent) },
                            onQuickConnect = { onConnectRecent(recent) },
                            onRemove = { onRemoveRecent(recent.target) },
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun RecentDeviceRow(
    device: RecentDevice,
    enabled: Boolean,
    onSelect: () -> Unit,
    onQuickConnect: () -> Unit,
    onRemove: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    Surface(
        modifier = Modifier
            .fillMaxWidth()
            .clip(MaterialTheme.shapes.small)
            .clickable(enabled = enabled, onClick = onSelect),
        shape = MaterialTheme.shapes.small,
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        border = BorderStroke(1.dp, extended.cardBorder),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Icon(
                imageVector = if (device.target.length == 6) Icons.Rounded.Key else Icons.Rounded.Computer,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.primary,
                modifier = Modifier.size(18.dp),
            )
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = device.label.ifBlank { formatDeviceId(device.target) },
                    style = MonoTelemetry.copy(fontSize = 13.sp),
                    color = MaterialTheme.colorScheme.onSurface,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = if (device.lastMode == ConnectRequest.MODE_VIEW) "View Only" else "Full Control",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            IconButton(
                onClick = onQuickConnect,
                enabled = enabled,
                modifier = Modifier.size(32.dp),
            ) {
                Icon(
                    imageVector = Icons.Rounded.PlayArrow,
                    contentDescription = "Reconnect",
                    tint = MaterialTheme.colorScheme.primary,
                    modifier = Modifier.size(20.dp),
                )
            }
            IconButton(
                onClick = onRemove,
                modifier = Modifier.size(32.dp),
            ) {
                Icon(
                    imageVector = Icons.Rounded.Close,
                    contentDescription = "Remove",
                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.size(16.dp),
                )
            }
        }
    }
}

@Composable
private fun AllowRemoteControlCard(
    uiState: NyaDeskUiState,
    onToggleHostMode: (Boolean) -> Unit,
    onRefreshPairingCode: () -> Unit,
    onCopyPairingCode: () -> Unit,
    onRequestMediaProjection: () -> Unit,
    onOpenAccessibilitySettings: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    val hostState = uiState.hostState
    var revealPairingCode by rememberSaveable { mutableStateOf(true) }

    val hasCode = uiState.pairingCode.isNotBlank()
    val isExpired = hasCode && uiState.pairingExpiresAtMs > 0L && uiState.pairingRemainingSec <= 0L
    val isUrgent = hasCode && uiState.pairingRemainingSec in 1..60

    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.surface,
        border = BorderStroke(1.dp, extended.cardBorder),
    ) {
        Column(
            modifier = Modifier.padding(18.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            // Card Header + Host Enable Switch
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Row(
                    modifier = Modifier.weight(1f),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    Surface(
                        shape = RoundedCornerShape(10.dp),
                        color = MaterialTheme.colorScheme.secondaryContainer,
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Cast,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.onSecondaryContainer,
                            modifier = Modifier.padding(8.dp).size(18.dp),
                        )
                    }
                    Column {
                        Text(
                            text = "Allow Remote Control",
                            style = MaterialTheme.typography.titleMedium,
                            color = MaterialTheme.colorScheme.onSurface,
                        )
                        Text(
                            text = "Share this Android screen as a host",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
                Switch(
                    checked = hostState.enabled,
                    onCheckedChange = onToggleHostMode,
                )
            }

            // Live 6-digit Pairing Code Box
            Surface(
                modifier = Modifier.fillMaxWidth(),
                shape = MaterialTheme.shapes.medium,
                color = MaterialTheme.colorScheme.surfaceContainer,
                border = BorderStroke(1.dp, extended.cardBorder),
            ) {
                Column(
                    modifier = Modifier.padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Text(
                            text = "PAIRING CODE (6 DIGITS)",
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        if (hasCode) {
                            val (ttlLabel, ttlFg, ttlBg) = when {
                                isExpired -> Triple("Expired", extended.danger, extended.dangerContainer)
                                isUrgent -> Triple(
                                    "TTL ${formatCountdown(uiState.pairingRemainingSec)}",
                                    extended.warning,
                                    extended.warningContainer,
                                )
                                uiState.pairingExpiresAtMs > 0L -> Triple(
                                    "TTL ${formatCountdown(uiState.pairingRemainingSec)}",
                                    extended.online,
                                    extended.onlineContainer,
                                )
                                else -> Triple("Active", extended.online, extended.onlineContainer)
                            }
                            Surface(
                                color = ttlBg,
                                shape = RoundedCornerShape(999.dp),
                            ) {
                                Text(
                                    text = ttlLabel,
                                    modifier = Modifier.padding(horizontal = 8.dp, vertical = 3.dp),
                                    style = MonoTelemetry.copy(fontSize = 11.sp),
                                    color = ttlFg,
                                )
                            }
                        }
                    }

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        val displayCode = when {
                            !hasCode -> "------"
                            !revealPairingCode -> "••• •••"
                            else -> formatPairingCode(uiState.pairingCode)
                        }
                        Text(
                            text = displayCode,
                            style = MonoCodeLarge,
                            color = if (!hasCode || isExpired) MaterialTheme.colorScheme.onSurfaceVariant
                            else MaterialTheme.colorScheme.onSurface,
                        )
                        Row(horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                            IconButton(
                                onClick = { revealPairingCode = !revealPairingCode },
                                enabled = hasCode,
                            ) {
                                Icon(
                                    imageVector = if (revealPairingCode) Icons.Rounded.VisibilityOff
                                    else Icons.Rounded.Visibility,
                                    contentDescription = if (revealPairingCode) "Hide code" else "Show code",
                                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                            IconButton(
                                onClick = onCopyPairingCode,
                                enabled = hasCode && !isExpired,
                            ) {
                                Icon(
                                    imageVector = Icons.Rounded.ContentCopy,
                                    contentDescription = "Copy pairing code",
                                    tint = if (hasCode && !isExpired) MaterialTheme.colorScheme.primary
                                    else MaterialTheme.colorScheme.outline,
                                )
                            }
                            IconButton(
                                onClick = onRefreshPairingCode,
                                enabled = !uiState.isRefreshingPairing,
                            ) {
                                if (uiState.isRefreshingPairing) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(18.dp),
                                        strokeWidth = 2.dp,
                                    )
                                } else {
                                    Icon(
                                        imageVector = Icons.Rounded.Refresh,
                                        contentDescription = "Refresh pairing code",
                                        tint = MaterialTheme.colorScheme.primary,
                                    )
                                }
                            }
                        }
                    }
                }
            }

            // Permissions & Readiness Checklist
            HorizontalDivider(color = extended.cardBorder)

            PermissionSetupRow(
                icon = Icons.AutoMirrored.Rounded.ScreenShare,
                title = "Screen Capture",
                subtitle = if (hostState.mediaProjectionGranted) {
                    val mbpsText = if (hostState.currentBitrateKbps % 1000 == 0) {
                        "${hostState.currentBitrateKbps / 1000}Mbps"
                    } else {
                        "${String.format(Locale.US, "%.1f", hostState.currentBitrateKbps / 1000f)}Mbps"
                    }
                    "MediaProjection active (${hostState.currentFps}fps · $mbpsText)"
                } else {
                    "Required to stream this device's display"
                },
                granted = hostState.mediaProjectionGranted,
                grantedLabel = "Granted",
                pendingLabel = "Required",
                actionLabel = if (hostState.mediaProjectionGranted) "Re-grant" else "Grant",
                onAction = onRequestMediaProjection,
            )

            PermissionSetupRow(
                icon = Icons.Rounded.AccessibilityNew,
                title = "Input Injection",
                subtitle = if (hostState.accessibilityEnabled) {
                    "Accessibility service connected for touch & keys"
                } else {
                    "Enable Accessibility service to allow remote control"
                },
                granted = hostState.accessibilityEnabled,
                grantedLabel = "Enabled",
                pendingLabel = "View Only",
                actionLabel = "Settings",
                onAction = onOpenAccessibilitySettings,
            )
        }
    }
}

@Composable
private fun PermissionSetupRow(
    icon: ImageVector,
    title: String,
    subtitle: String,
    granted: Boolean,
    grantedLabel: String,
    pendingLabel: String,
    actionLabel: String,
    onAction: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    val pillColor = if (granted) extended.online else extended.warning
    val pillBg = if (granted) extended.onlineContainer else extended.warningContainer

    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = if (granted) extended.online else MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.size(22.dp),
        )
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    text = title,
                    style = MaterialTheme.typography.titleSmall,
                    color = MaterialTheme.colorScheme.onSurface,
                )
                Surface(
                    color = pillBg,
                    shape = RoundedCornerShape(999.dp),
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 7.dp, vertical = 2.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(3.dp),
                    ) {
                        Icon(
                            imageVector = if (granted) Icons.Rounded.CheckCircle else Icons.Rounded.WarningAmber,
                            contentDescription = null,
                            tint = pillColor,
                            modifier = Modifier.size(12.dp),
                        )
                        Text(
                            text = if (granted) grantedLabel else pendingLabel,
                            style = MaterialTheme.typography.labelSmall,
                            color = pillColor,
                        )
                    }
                }
            }
            Text(
                text = subtitle,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        if (granted) {
            OutlinedButton(
                onClick = onAction,
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                shape = MaterialTheme.shapes.small,
            ) {
                Text(actionLabel, style = MaterialTheme.typography.labelMedium)
            }
        } else {
            FilledTonalButton(
                onClick = onAction,
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
                shape = MaterialTheme.shapes.small,
            ) {
                Text(actionLabel, style = MaterialTheme.typography.labelMedium)
            }
        }
    }
}
