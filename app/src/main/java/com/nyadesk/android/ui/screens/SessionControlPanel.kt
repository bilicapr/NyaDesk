package com.nyadesk.android.ui.screens

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.nyadesk.android.R
import com.nyadesk.android.ui.theme.NyaDeskTheme

/** Keep the desktop visible: dock at the side in landscape, at the bottom in portrait. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun SessionControlPanel(
    selectedRes: String?, selectedCodec: String, selectedFps: Int?,
    controlEnabled: Boolean, mayControl: Boolean, localViewOnly: Boolean, showKeys: Boolean,
    onToggleKeys: () -> Unit, onToggleViewOnly: () -> Unit, onKeyframe: () -> Unit,
    onResetZoom: () -> Unit, onDisconnect: () -> Unit, onDismiss: () -> Unit,
    onApply: (resolution: String?, codec: String?, fps: Int?) -> Unit,
) {
    val resolutions = listOf("auto" to stringResource(R.string.auto), "native" to stringResource(R.string.native_resolution),
        "1080p" to "1080p", "720p" to "720p", "540p" to "540p")
    val fpsOptions = listOf(30, 60, 90, 120)
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false)) {
        NyaDeskTheme(darkTheme = true) {
            BoxWithConstraints(Modifier.fillMaxSize()) {
                val wide = maxWidth > maxHeight
                Box(Modifier.matchParentSize().clickable(onClick = onDismiss))
                val panel = if (wide) Modifier.align(Alignment.CenterEnd).width((maxWidth * .48f).coerceAtMost(380.dp)).fillMaxHeight()
                    else Modifier.align(Alignment.BottomCenter).fillMaxWidth().heightIn(max = maxHeight * .8f)
                Surface(modifier = panel, shape = MaterialTheme.shapes.medium) {
                    Column(Modifier.verticalScroll(rememberScrollState()).padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Text(stringResource(R.string.session_actions), Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                            TextButton(onClick = onDismiss) { Text(stringResource(R.string.panel_done)) }
                        }
                        FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            FilterChip(selected = showKeys && controlEnabled, enabled = controlEnabled, onClick = onToggleKeys,
                                label = { Text(stringResource(R.string.toggle_keys)) })
                            if (mayControl) FilterChip(selected = localViewOnly, onClick = onToggleViewOnly,
                                label = { Text(stringResource(R.string.view_only)) })
                            TextButton(onClick = onResetZoom) { Text(stringResource(R.string.reset_zoom)) }
                            TextButton(onClick = onKeyframe) { Text(stringResource(R.string.force_idr)) }
                        }
                        HorizontalDivider()
                        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(stringResource(R.string.resolution), style = MaterialTheme.typography.titleSmall)
                            FlowRow(
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                verticalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                resolutions.forEach { (key, label) ->
                                    FilterChip(
                                        selected = selectedRes == key,
                                        onClick = { onApply(key, null, null) },
                                        label = { Text(label) },
                                    )
                                }
                            }
                        }

                        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(stringResource(R.string.codec), style = MaterialTheme.typography.titleSmall)
                            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                FilterChip(
                                    selected = selectedCodec.contains("264", true),
                                    onClick = { onApply(null, "h264", null) },
                                    label = { Text("H.264") },
                                )
                                FilterChip(
                                    selected = selectedCodec.contains("265", true) || selectedCodec.equals("hevc", true),
                                    onClick = { onApply(null, "hevc", null) },
                                    label = { Text("H.265 (HEVC)") },
                                )
                            }
                        }

                        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            Text(stringResource(R.string.frame_rate), style = MaterialTheme.typography.titleSmall)
                            FlowRow(
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                verticalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                fpsOptions.forEach { fps ->
                                    FilterChip(
                                        selected = selectedFps == fps,
                                        onClick = { onApply(null, null, fps) },
                                        label = { Text("${fps}fps") },
                                    )
                                }
                            }
                        }
                        HorizontalDivider()
                        TextButton(onClick = onDisconnect) { Text(stringResource(R.string.disconnect), color = MaterialTheme.colorScheme.error) }
                    }
                }
            }
        }
    }
}
