package com.nyadesk.android.ui.screens

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.WifiOff
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nyadesk.android.R
import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.SessionStateEvent
import com.nyadesk.android.ui.theme.MonoTelemetry
import com.nyadesk.android.ui.theme.NyaDeskTheme

@Composable
internal fun ConnectingOverlay(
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
                        stringResource(R.string.authorizing)
                    } else {
                        stringResource(R.string.connecting_device)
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
                    Text(stringResource(R.string.cancel), color = extended.hudOnSurface)
                }
            }
        }
    }
}

@Composable
internal fun SessionEndedOverlay(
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
                    text = if (isFailed) stringResource(R.string.connection_lost) else stringResource(R.string.session_closed),
                    style = MaterialTheme.typography.titleLarge,
                    color = extended.hudOnSurface,
                )
                Text(
                    text = state.errorMessage?.takeIf { it.isNotBlank() }
                        ?: stringResource(R.string.session_ended_hint),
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
                        Text(stringResource(R.string.home), color = extended.hudOnSurface)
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
                        Text(stringResource(R.string.reconnect))
                    }
                }
            }
        }
    }
}
