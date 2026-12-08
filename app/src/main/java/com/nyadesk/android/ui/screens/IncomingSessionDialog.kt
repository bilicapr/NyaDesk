package com.nyadesk.android.ui.screens

import android.os.SystemClock
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Security
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.nyadesk.android.R
import com.nyadesk.android.core.IncomingSessionEvent
import com.nyadesk.android.ui.theme.MonoTelemetry
import com.nyadesk.android.ui.theme.NyaDeskTheme
import com.nyadesk.android.domain.devices.formatDeviceId
import kotlinx.coroutines.delay

private const val DEFAULT_APPROVAL_TIMEOUT_SEC = 45

@Composable
fun IncomingSessionDialog(
    incoming: IncomingSessionEvent,
    onAllowControl: (sessionId: String) -> Unit,
    onAllowViewOnly: (sessionId: String) -> Unit,
    onReject: (sessionId: String, reason: String) -> Unit,
    timeoutSeconds: Int = DEFAULT_APPROVAL_TIMEOUT_SEC,
) {
    val extended = NyaDeskTheme.extendedColors
    val deadline = rememberSaveable(incoming.sessionId) { SystemClock.elapsedRealtime() + timeoutSeconds * 1000L }
    var remainingSec by remember(incoming.sessionId) { mutableIntStateOf(timeoutSeconds) }

    LaunchedEffect(incoming.sessionId) {
        while (true) {
            val left = deadline - SystemClock.elapsedRealtime()
            remainingSec = ((left.coerceAtLeast(0L) + 999L) / 1000L).toInt()
            if (left <= 0) break
            delay(minOf(left, 1000L))
        }
        onReject(incoming.sessionId, "Approval timed out")
    }

    val isUrgent = remainingSec <= 10
    val shieldColor = if (incoming.hasPairingCode) MaterialTheme.colorScheme.primary else extended.warning

    Dialog(
        onDismissRequest = { onReject(incoming.sessionId, "Rejected by user") },
        properties = DialogProperties(
            dismissOnBackPress = true,
            dismissOnClickOutside = false,
            usePlatformDefaultWidth = false,
        ),
    ) {
        Surface(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp),
            shape = MaterialTheme.shapes.extraLarge,
            color = MaterialTheme.colorScheme.surface,
            tonalElevation = 6.dp,
            border = BorderStroke(1.dp, extended.cardBorder),
        ) {
            Column(
                modifier = Modifier.padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(14.dp),
            ) {
                // Header + Countdown Badge
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                        modifier = Modifier.weight(1f),
                    ) {
                        Surface(
                            shape = RoundedCornerShape(10.dp),
                            color = shieldColor.copy(alpha = 0.14f),
                        ) {
                            Icon(
                                imageVector = Icons.Rounded.Security,
                                contentDescription = null,
                                tint = shieldColor,
                                modifier = Modifier.padding(8.dp).size(20.dp),
                            )
                        }
                        Text(
                            text = stringResource(R.string.incoming_title),
                            style = MaterialTheme.typography.titleLarge,
                            color = MaterialTheme.colorScheme.onSurface,
                        )
                    }
                    Surface(
                        color = if (isUrgent) extended.dangerContainer else extended.warningContainer,
                        shape = RoundedCornerShape(999.dp),
                    ) {
                        Text(
                            text = "${remainingSec}s",
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                            style = MonoTelemetry,
                            color = if (isUrgent) extended.danger else extended.warning,
                        )
                    }
                }

                // Pairing Code Verification Callout
                Surface(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.small,
                    color = if (incoming.hasPairingCode) {
                        MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.55f)
                    } else {
                        extended.warningContainer
                    },
                ) {
                    Text(
                        text = if (incoming.hasPairingCode) {
                            stringResource(R.string.caller_verified)
                        } else {
                            stringResource(R.string.caller_unverified)
                        },
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp),
                        style = MaterialTheme.typography.bodySmall,
                        color = if (incoming.hasPairingCode) {
                            MaterialTheme.colorScheme.onPrimaryContainer
                        } else {
                            extended.warning
                        },
                    )
                }

                // Caller Details Box
                Surface(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.medium,
                    color = MaterialTheme.colorScheme.surfaceContainerLow,
                    border = BorderStroke(1.dp, extended.cardBorder),
                ) {
                    Column(
                        modifier = Modifier.padding(14.dp),
                        verticalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        IncomingDetailRow(
                            label = stringResource(R.string.device_id),
                            value = formatDeviceId(incoming.fromDeviceId),
                            monospace = true,
                        )
                        IncomingDetailRow(
                            label = stringResource(R.string.name),
                            value = incoming.fromName.ifBlank { stringResource(R.string.unknown_device) },
                        )
                        IncomingDetailRow(
                            label = stringResource(R.string.platform),
                            value = incoming.fromPlatform.ifBlank { stringResource(R.string.unknown) },
                        )
                        IncomingDetailRow(
                            label = stringResource(R.string.public_ip),
                            value = incoming.fromPublicIp.ifBlank { stringResource(R.string.direct_unknown) },
                            monospace = incoming.fromPublicIp.isNotBlank(),
                        )
                    }
                }

                // Action Buttons
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (incoming.allowControl) {
                        Button(
                            onClick = { onAllowControl(incoming.sessionId) },
                            modifier = Modifier
                                .fillMaxWidth()
                                .height(46.dp),
                            shape = MaterialTheme.shapes.small,
                            colors = ButtonDefaults.buttonColors(
                                containerColor = extended.online,
                                contentColor = Color.White,
                            ),
                        ) {
                            Icon(
                                imageVector = Icons.Rounded.Check,
                                contentDescription = null,
                                modifier = Modifier.size(18.dp),
                            )
                            Spacer(modifier = Modifier.width(8.dp))
                            Text(stringResource(R.string.allow_control), fontWeight = FontWeight.SemiBold)
                        }
                    }

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        OutlinedButton(
                            onClick = { onAllowViewOnly(incoming.sessionId) },
                            modifier = Modifier
                                .weight(1f)
                                .height(44.dp),
                            shape = MaterialTheme.shapes.small,
                            contentPadding = PaddingValues(horizontal = 12.dp),
                        ) {
                            Icon(
                                imageVector = Icons.Rounded.Visibility,
                                contentDescription = null,
                                modifier = Modifier.size(16.dp),
                            )
                            Spacer(modifier = Modifier.width(6.dp))
                            Text(stringResource(R.string.view_only))
                        }

                        Button(
                            onClick = { onReject(incoming.sessionId, "Rejected by user") },
                            modifier = Modifier
                                .weight(1f)
                                .height(44.dp),
                            shape = MaterialTheme.shapes.small,
                            colors = ButtonDefaults.buttonColors(
                                containerColor = extended.danger,
                                contentColor = Color.White,
                            ),
                            contentPadding = PaddingValues(horizontal = 12.dp),
                        ) {
                            Icon(
                                imageVector = Icons.Rounded.Close,
                                contentDescription = null,
                                modifier = Modifier.size(16.dp),
                            )
                            Spacer(modifier = Modifier.width(6.dp))
                            Text(stringResource(R.string.reject))
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun IncomingDetailRow(
    label: String,
    value: String,
    monospace: Boolean = false,
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(
            text = label,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.width(84.dp),
        )
        Text(
            text = value,
            style = if (monospace) MonoTelemetry.copy(fontSize = 13.sp) else MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.SemiBold,
            color = MaterialTheme.colorScheme.onSurface,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
