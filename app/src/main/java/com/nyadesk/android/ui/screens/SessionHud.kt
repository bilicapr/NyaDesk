package com.nyadesk.android.ui.screens

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.CenterFocusStrong
import androidx.compose.material.icons.rounded.ExpandLess
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material.icons.rounded.Keyboard
import androidx.compose.material.icons.rounded.KeyboardHide
import androidx.compose.material.icons.rounded.MoreVert
import androidx.compose.material.icons.rounded.Mouse
import androidx.compose.material.icons.rounded.TouchApp
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nyadesk.android.R
import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.SessionStateEvent
import com.nyadesk.android.core.TouchInputMode
import com.nyadesk.android.ui.theme.MonoTelemetry
import com.nyadesk.android.ui.theme.NyaDeskTheme
import java.util.Locale
import kotlin.math.roundToInt

@Composable
internal fun CollapsedHudPill(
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
                contentDescription = stringResource(R.string.expand_toolbar),
                tint = extended.hudOnSurfaceMuted,
                modifier = Modifier.size(18.dp),
            )
        }
    }
}

@Composable
internal fun ExpandedHudToolbar(
    state: ControllerSessionState,
    localViewOnly: Boolean,
    keyboardVisible: Boolean,
    zoomScale: Float,
    onOpenPanel: () -> Unit,
    onToggleTouchMode: () -> Unit,
    onToggleKeyboard: () -> Unit,
    onResetZoom: () -> Unit,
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
                contentDescription = if (isTouchpad) stringResource(R.string.switch_direct) else stringResource(R.string.switch_trackpad),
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
                enabled = state.isConnected && state.permission.control && !localViewOnly,
                onClick = onToggleKeyboard,
                contentDescription = if (keyboardVisible) stringResource(R.string.hide_keyboard) else stringResource(R.string.show_keyboard),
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
                    contentDescription = stringResource(R.string.reset_zoom),
                ) {
                    Icon(
                        imageVector = Icons.Rounded.CenterFocusStrong,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp),
                    )
                }
            }

            HudIconPillButton(active = false, onClick = onOpenPanel,
                contentDescription = stringResource(R.string.session_actions)) {
                Icon(Icons.Rounded.MoreVert, null, Modifier.size(18.dp))
            }

            // Collapse HUD button
            IconButton(
                onClick = onCollapse,
                modifier = Modifier.size(34.dp),
            ) {
                Icon(
                    imageVector = Icons.Rounded.ExpandLess,
                    contentDescription = stringResource(R.string.collapse_toolbar),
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
    enabled: Boolean = true,
    content: @Composable () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    Surface(
        onClick = onClick,
        enabled = enabled,
        shape = RoundedCornerShape(10.dp),
        color = if (active) MaterialTheme.colorScheme.primary else Color.White.copy(alpha = 0.09f),
        contentColor = if (active) MaterialTheme.colorScheme.onPrimary else extended.hudOnSurface,
        modifier = Modifier.size(40.dp).semantics { this.contentDescription = contentDescription },
    ) {
        Box(contentAlignment = Alignment.Center) {
            content()
        }
    }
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
