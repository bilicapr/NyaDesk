package com.nyadesk.android.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Tune
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import com.nyadesk.android.R
import com.nyadesk.android.ui.theme.MonoTelemetry
import com.nyadesk.android.ui.theme.NyaDeskTheme
import com.nyadesk.android.ui.viewmodel.SettingsFormState
import java.util.Locale
import kotlin.math.roundToInt

@Composable
private fun resolutionOptions() = listOf(
    "auto" to stringResource(R.string.auto_1080),
    "native" to stringResource(R.string.native_resolution),
    "1080p" to "1080p",
    "720p" to "720p",
    "540p" to "540p",
)

private val FPS_OPTIONS = listOf(30, 60, 90, 120, 144, 165, 240)
private val BITRATE_PRESETS_KBPS = listOf(4000, 8000, 14000, 20000, 30000)

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
internal fun HostQualitySettingsCard(form: SettingsFormState, onUpdateForm: ((SettingsFormState) -> SettingsFormState) -> Unit) {
    val extended = NyaDeskTheme.extendedColors
    SettingsCard(
        icon = Icons.Rounded.Tune,
        title = stringResource(R.string.host_quality),
        subtitle = stringResource(R.string.quality_summary),
    ) {
        // Codec selector
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(
                text = stringResource(R.string.video_codec),
                style = MaterialTheme.typography.titleSmall,
                color = MaterialTheme.colorScheme.onSurface,
            )
            SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                SegmentedButton(
                    selected = form.codec.equals("h264", ignoreCase = true),
                    onClick = { onUpdateForm { it.copy(codec = "h264") } },
                    shape = SegmentedButtonDefaults.itemShape(index = 0, count = 2),
                ) {
                    Text("H.264 (AVC)")
                }
                SegmentedButton(
                    selected = form.codec.equals("hevc", ignoreCase = true),
                    onClick = { onUpdateForm { it.copy(codec = "hevc") } },
                    shape = SegmentedButtonDefaults.itemShape(index = 1, count = 2),
                ) {
                    Text("H.265 (HEVC)")
                }
            }
        }

        HorizontalDivider(color = extended.cardBorder)

        // Resolution selector
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(
                text = stringResource(R.string.resolution),
                style = MaterialTheme.typography.titleSmall,
                color = MaterialTheme.colorScheme.onSurface,
            )
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                resolutionOptions().forEach { (key, label) ->
                    FilterChip(
                        selected = form.resolution.equals(key, ignoreCase = true),
                        onClick = { onUpdateForm { it.copy(resolution = key) } },
                        label = { Text(label) },
                    )
                }
            }
        }

        HorizontalDivider(color = extended.cardBorder)

        // FPS selector
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.target_fps),
                    style = MaterialTheme.typography.titleSmall,
                    color = MaterialTheme.colorScheme.onSurface,
                )
                Text(
                    text = "${form.fps} fps",
                    style = MonoTelemetry,
                    color = MaterialTheme.colorScheme.primary,
                )
            }
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                FPS_OPTIONS.forEach { fps ->
                    FilterChip(
                        selected = form.fps == fps,
                        onClick = { onUpdateForm { it.copy(fps = fps) } },
                        label = { Text("$fps") },
                    )
                }
            }
        }

        HorizontalDivider(color = extended.cardBorder)

        // Bitrate slider + presets
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = stringResource(R.string.target_bitrate),
                    style = MaterialTheme.typography.titleSmall,
                    color = MaterialTheme.colorScheme.onSurface,
                )
                Text(
                    text = "${form.bitrateKbps} kbps (${String.format(Locale.US, "%.1f", form.bitrateKbps / 1000f)} Mbps)",
                    style = MonoTelemetry,
                    color = MaterialTheme.colorScheme.primary,
                )
            }
            Slider(
                value = form.bitrateKbps.coerceIn(1000, 30000).toFloat(),
                onValueChange = { raw ->
                    val stepped = ((raw / 500f).roundToInt() * 500).coerceIn(1000, 30000)
                    onUpdateForm { it.copy(bitrateKbps = stepped) }
                },
                valueRange = 1000f..30000f,
                modifier = Modifier.fillMaxWidth(),
            )
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                BITRATE_PRESETS_KBPS.forEach { preset ->
                    FilterChip(
                        selected = form.bitrateKbps == preset,
                        onClick = { onUpdateForm { it.copy(bitrateKbps = preset) } },
                        label = { Text("${preset / 1000} Mbps") },
                    )
                }
            }
            Text(
                text = stringResource(R.string.abr_hint),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}
