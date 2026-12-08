package com.nyadesk.android.ui.screens

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ScreenShare
import androidx.compose.material.icons.rounded.AccessibilityNew
import androidx.compose.material.icons.rounded.Cast
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material.icons.rounded.VisibilityOff
import androidx.compose.material.icons.rounded.WarningAmber
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nyadesk.android.R
import com.nyadesk.android.ui.theme.MonoCodeLarge
import com.nyadesk.android.ui.theme.MonoTelemetry
import com.nyadesk.android.ui.theme.NyaDeskTheme
import com.nyadesk.android.ui.viewmodel.NyaDeskUiState
import com.nyadesk.android.ui.viewmodel.formatCountdown
import com.nyadesk.android.domain.devices.PairingMode
import com.nyadesk.android.domain.devices.formatPairingCode
import java.util.Locale

@Composable
internal fun AllowRemoteControlCard(
    uiState: NyaDeskUiState,
    onToggleHostMode: (Boolean) -> Unit,
    onRefreshPairingCode: () -> Unit,
    onCopyPairingCode: () -> Unit,
    onRequestMediaProjection: () -> Unit,
    onOpenAccessibilitySettings: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    val hostState = uiState.hostState
    // Reveal a reusable secret only when explicitly requested.
    var revealPairingCode by remember(uiState.pairingCode) { mutableStateOf(false) }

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
                            text = stringResource(R.string.allow_remote),
                            style = MaterialTheme.typography.titleMedium,
                            color = MaterialTheme.colorScheme.onSurface,
                        )
                        Text(
                            text = stringResource(R.string.share_android),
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
                            text = stringResource(
                                if (uiState.deviceInfo.pairingMode == PairingMode.CUSTOM.wireValue) R.string.pairing_custom
                                else R.string.pairing_caption,
                            ),
                            modifier = Modifier.weight(1f).padding(end = 8.dp),
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        if (hasCode) {
                            val (ttlLabel, ttlFg, ttlBg) = when {
                                !uiState.serverOnline -> Triple(stringResource(R.string.offline), extended.warning, extended.warningContainer)
                                isExpired -> Triple(stringResource(R.string.expired), extended.danger, extended.dangerContainer)
                                isUrgent -> Triple(
                                    stringResource(R.string.expires_in, formatCountdown(uiState.pairingRemainingSec)),
                                    extended.warning,
                                    extended.warningContainer,
                                )
                                uiState.pairingExpiresAtMs > 0L -> Triple(
                                    stringResource(R.string.expires_in, formatCountdown(uiState.pairingRemainingSec)),
                                    extended.online,
                                    extended.onlineContainer,
                                )
                                else -> Triple(stringResource(R.string.active), extended.online, extended.onlineContainer)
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

                    if (!hasCode && uiState.serverOnline) {
                        Text(
                            stringResource(R.string.pairing_pending),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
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
                                    contentDescription = if (revealPairingCode) stringResource(R.string.hide_code) else stringResource(R.string.show_code),
                                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                            IconButton(
                                onClick = onCopyPairingCode,
                                enabled = uiState.activePairingCode != null,
                            ) {
                                Icon(
                                    imageVector = Icons.Rounded.ContentCopy,
                                    contentDescription = stringResource(R.string.copy_code),
                                    tint = if (uiState.activePairingCode != null) MaterialTheme.colorScheme.primary
                                    else MaterialTheme.colorScheme.outline,
                                )
                            }
                            IconButton(
                                onClick = onRefreshPairingCode,
                                enabled = uiState.serverOnline && !uiState.isRefreshingPairing,
                            ) {
                                if (uiState.isRefreshingPairing) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(18.dp),
                                        strokeWidth = 2.dp,
                                    )
                                } else {
                                    Icon(
                                        imageVector = Icons.Rounded.Refresh,
                                        contentDescription = stringResource(R.string.refresh_code),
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
                title = stringResource(R.string.screen_capture),
                subtitle = if (hostState.mediaProjectionGranted) {
                    val mbpsText = if (hostState.currentBitrateKbps % 1000 == 0) {
                        "${hostState.currentBitrateKbps / 1000}Mbps"
                    } else {
                        "${String.format(Locale.US, "%.1f", hostState.currentBitrateKbps / 1000f)}Mbps"
                    }
                    stringResource(R.string.capture_active, hostState.currentFps, mbpsText)
                } else {
                    stringResource(R.string.capture_required)
                },
                granted = hostState.mediaProjectionGranted,
                grantedLabel = stringResource(R.string.granted),
                pendingLabel = stringResource(R.string.required),
                actionLabel = if (hostState.mediaProjectionGranted) stringResource(R.string.regrant) else stringResource(R.string.grant),
                onAction = onRequestMediaProjection,
            )

            PermissionSetupRow(
                icon = Icons.Rounded.AccessibilityNew,
                title = stringResource(R.string.remote_input),
                subtitle = if (hostState.accessibilityEnabled) {
                    stringResource(R.string.accessibility_connected)
                } else {
                    stringResource(R.string.enable_accessibility)
                },
                granted = hostState.accessibilityEnabled,
                grantedLabel = stringResource(R.string.enabled),
                pendingLabel = stringResource(R.string.view_only),
                actionLabel = stringResource(R.string.settings),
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
