package com.nyadesk.android.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.nyadesk.android.R

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun QualitySwitchDialog(
    currentCodec: String,
    onDismiss: () -> Unit,
    onApply: (resolution: String?, codec: String?, fps: Int?) -> Unit,
) {
    var selectedRes by remember { mutableStateOf("auto") }
    var selectedCodec by remember {
        mutableStateOf(if (currentCodec.contains("265", true) || currentCodec.contains("HEVC", true)) "hevc" else "h264")
    }
    var selectedFps by remember { mutableStateOf(60) }

    val resolutions = listOf("auto" to stringResource(R.string.auto), "native" to stringResource(R.string.native_resolution), "1080p" to "1080p", "720p" to "720p", "540p" to "540p")
    val fpsOptions = listOf(30, 60, 90, 120)

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.stream_quality)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(14.dp)) {
                Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text(stringResource(R.string.resolution), style = MaterialTheme.typography.titleSmall)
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
                    Text(stringResource(R.string.codec), style = MaterialTheme.typography.titleSmall)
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
                    Text(stringResource(R.string.frame_rate), style = MaterialTheme.typography.titleSmall)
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
                Text(stringResource(R.string.apply))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(stringResource(R.string.cancel))
            }
        },
    )
}
