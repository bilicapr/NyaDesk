package com.nyadesk.android.ui.screens

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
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
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.Cloud
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Security
import androidx.compose.material.icons.rounded.Tune
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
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
import androidx.compose.material3.Slider
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nyadesk.android.ui.theme.MonoTelemetry
import com.nyadesk.android.ui.theme.NyaDeskTheme
import com.nyadesk.android.ui.viewmodel.NyaDeskUiState
import com.nyadesk.android.ui.viewmodel.SettingsFormState
import java.util.Locale
import kotlin.math.roundToInt

private val RESOLUTION_OPTIONS = listOf(
    "auto" to "Auto (1080p)",
    "native" to "Native",
    "1080p" to "1080p",
    "720p" to "720p",
    "540p" to "540p",
)

private val FPS_OPTIONS = listOf(30, 60, 90, 120, 144, 165, 240)
private val BITRATE_PRESETS_KBPS = listOf(4000, 8000, 14000, 20000, 30000)

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
fun SettingsScreen(
    uiState: NyaDeskUiState,
    onNavigateBack: () -> Unit,
    onReloadDeviceInfo: () -> Unit,
    onUpdateForm: ((SettingsFormState) -> SettingsFormState) -> Unit,
    onResetForm: () -> Unit,
    onSaveSettings: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val form = uiState.settingsForm
    val extended = NyaDeskTheme.extendedColors

    Scaffold(
        modifier = modifier.fillMaxSize(),
        containerColor = MaterialTheme.colorScheme.background,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = MaterialTheme.colorScheme.background,
                ),
                navigationIcon = {
                    IconButton(onClick = onNavigateBack) {
                        Icon(
                            imageVector = Icons.AutoMirrored.Rounded.ArrowBack,
                            contentDescription = "Back",
                        )
                    }
                },
                title = {
                    Column {
                        Text(
                            text = "Settings",
                            style = MaterialTheme.typography.titleLarge,
                        )
                        if (form.isDirty) {
                            Text(
                                text = "Unsaved changes",
                                style = MaterialTheme.typography.bodySmall,
                                color = extended.warning,
                            )
                        }
                    }
                },
                actions = {
                    IconButton(
                        onClick = onReloadDeviceInfo,
                        enabled = !form.isSaving,
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Refresh,
                            contentDescription = "Sync from engine",
                        )
                    }
                    Button(
                        onClick = onSaveSettings,
                        enabled = !form.isSaving,
                        contentPadding = PaddingValues(horizontal = 14.dp, vertical = 6.dp),
                        modifier = Modifier.padding(end = 8.dp),
                        shape = MaterialTheme.shapes.small,
                    ) {
                        if (form.isSaving) {
                            CircularProgressIndicator(
                                modifier = Modifier.size(16.dp),
                                strokeWidth = 2.dp,
                                color = MaterialTheme.colorScheme.onPrimary,
                            )
                        } else {
                            Icon(
                                imageVector = Icons.Rounded.Check,
                                contentDescription = null,
                                modifier = Modifier.size(16.dp),
                            )
                            Spacer(modifier = Modifier.width(4.dp))
                            Text("Save")
                        }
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
            // Section 1: Network & Signaling
            item(key = "network_section") {
                SettingsCard(
                    icon = Icons.Rounded.Cloud,
                    title = "Signaling & Network",
                    subtitle = "Server endpoint, STUN ICE servers, and relay fallback",
                ) {
                    OutlinedTextField(
                        value = form.serverUrl,
                        onValueChange = { url -> onUpdateForm { it.copy(serverUrl = url) } },
                        modifier = Modifier.fillMaxWidth(),
                        singleLine = true,
                        label = { Text("Signaling Server URL") },
                        placeholder = { Text("https://signaling.example.com") },
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                        shape = MaterialTheme.shapes.small,
                    )

                    OutlinedTextField(
                        value = form.stunServersText,
                        onValueChange = { stun -> onUpdateForm { it.copy(stunServersText = stun) } },
                        modifier = Modifier.fillMaxWidth(),
                        minLines = 2,
                        maxLines = 4,
                        label = { Text("STUN Servers (one per line)") },
                        placeholder = { Text("stun.cloudflare.com:3478") },
                        textStyle = MonoTelemetry.copy(fontSize = 13.sp),
                        shape = MaterialTheme.shapes.small,
                    )

                    HorizontalDivider(color = extended.cardBorder)

                    SettingsSwitchRow(
                        title = "Enable Relay Fallback",
                        subtitle = "Route encrypted QUIC over WebSocket relay when symmetric NAT blocks P2P",
                        checked = form.enableRelay,
                        onCheckedChange = { enabled -> onUpdateForm { it.copy(enableRelay = enabled) } },
                    )

                    AnimatedVisibility(visible = form.enableRelay) {
                        OutlinedTextField(
                            value = form.relayUrl,
                            onValueChange = { url -> onUpdateForm { it.copy(relayUrl = url) } },
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(top = 6.dp),
                            singleLine = true,
                            label = { Text("Custom Relay URL (optional)") },
                            placeholder = { Text("Leave blank to use signaling server /v1/relay") },
                            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                            shape = MaterialTheme.shapes.small,
                        )
                    }

                    HorizontalDivider(color = extended.cardBorder)

                    SettingsSwitchRow(
                        title = "Allow Insecure HTTP",
                        subtitle = "Dev/LAN testing only — allows plaintext http:// signaling to non-loopback hosts",
                        checked = form.allowInsecureHttp,
                        onCheckedChange = { allow -> onUpdateForm { it.copy(allowInsecureHttp = allow) } },
                    )
                }
            }

            // Section 2: Host Security Defaults
            item(key = "host_security_section") {
                SettingsCard(
                    icon = Icons.Rounded.Security,
                    title = "Host Security Defaults",
                    subtitle = "Default approval and input policy when sharing this device",
                ) {
                    SettingsSwitchRow(
                        title = "Auto-Accept Connections",
                        subtitle = "Automatically approve incoming sessions with a valid pairing code",
                        checked = form.autoAccept,
                        onCheckedChange = { auto -> onUpdateForm { it.copy(autoAccept = auto) } },
                    )

                    HorizontalDivider(color = extended.cardBorder)

                    SettingsSwitchRow(
                        title = "Allow Remote Input Control",
                        subtitle = "Permit approved controllers to inject touch and keyboard input",
                        checked = form.allowControl,
                        onCheckedChange = { allow -> onUpdateForm { it.copy(allowControl = allow) } },
                    )
                }
            }

            // Section 3: Host Video Quality
            item(key = "host_quality_section") {
                SettingsCard(
                    icon = Icons.Rounded.Tune,
                    title = "Host Video Quality",
                    subtitle = "Encoder defaults applied when streaming this device's screen",
                ) {
                    // Codec selector
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(
                            text = "Video Codec",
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
                            text = "Resolution",
                            style = MaterialTheme.typography.titleSmall,
                            color = MaterialTheme.colorScheme.onSurface,
                        )
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            RESOLUTION_OPTIONS.forEach { (key, label) ->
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
                                text = "Target Frame Rate",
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
                                text = "Target Bitrate",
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
                            text = "Adaptive bitrate automatically steps down during network congestion.",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
            }

            // Section 4: Footer Actions & Device Metadata
            item(key = "device_meta") {
                Surface(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.large,
                    color = MaterialTheme.colorScheme.surfaceContainerLow,
                    border = BorderStroke(1.dp, extended.cardBorder),
                ) {
                    Column(
                        modifier = Modifier.padding(16.dp),
                        verticalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Text(
                            text = "Engine Information",
                            style = MaterialTheme.typography.titleSmall,
                            color = MaterialTheme.colorScheme.onSurface,
                        )
                        Text(
                            text = "Device ID: ${uiState.formattedDeviceId}",
                            style = MonoTelemetry,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        Text(
                            text = "Platform: ${uiState.deviceInfo.platform.ifBlank { "android" }} · Engine: ${uiState.deviceInfo.version.ifBlank { "v0.2" }}",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        if (form.isDirty) {
                            Spacer(modifier = Modifier.height(6.dp))
                            OutlinedButton(
                                onClick = onResetForm,
                                modifier = Modifier.fillMaxWidth(),
                                shape = MaterialTheme.shapes.small,
                            ) {
                                Text("Discard Unsaved Changes")
                            }
                        }
                    }
                }
            }

            item(key = "settings_bottom_spacer") {
                Spacer(modifier = Modifier.height(16.dp))
            }
        }
    }
}

@Composable
private fun SettingsCard(
    icon: ImageVector,
    title: String,
    subtitle: String,
    content: @Composable () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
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
                Icon(
                    imageVector = icon,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.primary,
                    modifier = Modifier.size(20.dp),
                )
                Column {
                    Text(
                        text = title,
                        style = MaterialTheme.typography.titleMedium,
                        color = MaterialTheme.colorScheme.onSurface,
                    )
                    Text(
                        text = subtitle,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
            content()
        }
    }
}

@Composable
private fun SettingsSwitchRow(
    title: String,
    subtitle: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = title,
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.Medium,
                color = MaterialTheme.colorScheme.onSurface,
            )
            Text(
                text = subtitle,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Switch(
            checked = checked,
            onCheckedChange = onCheckedChange,
        )
    }
}
