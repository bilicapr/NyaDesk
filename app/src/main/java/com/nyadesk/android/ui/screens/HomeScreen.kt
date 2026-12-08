package com.nyadesk.android.ui.screens

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.Devices
import androidx.compose.material.icons.rounded.History
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material.icons.rounded.Share
import androidx.compose.material.icons.rounded.Star
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.unit.dp
import com.nyadesk.android.R
import com.nyadesk.android.domain.devices.RecentDevice
import com.nyadesk.android.ui.viewmodel.NyaDeskUiState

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
    onAddFavorite: (String, String) -> Unit,
    onToggleFavorite: (String) -> Unit,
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
    val context = LocalContext.current
    val clipboard = LocalClipboardManager.current
    var tab by rememberSaveable { mutableStateOf(DeskTab.Assist) }
    var list by rememberSaveable { mutableStateOf<DeviceList?>(null) }
    var adding by rememberSaveable { mutableStateOf(false) }
    BackHandler(enabled = !adding && (list != null || tab != DeskTab.Assist)) {
        if (list != null) list = null else tab = DeskTab.Assist
    }
    if (adding) AddFavoriteSheet(onDismiss = { adding = false }, onAdd = onAddFavorite)

    Scaffold(
        modifier = modifier.fillMaxSize(),
        containerColor = MaterialTheme.colorScheme.background,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.background),
                navigationIcon = {
                    if (list != null) IconButton(onClick = { list = null }) {
                        Icon(Icons.AutoMirrored.Rounded.ArrowBack, stringResource(R.string.back))
                    }
                },
                title = { Text(stringResource(list?.title ?: tab.title), style = MaterialTheme.typography.titleLarge) },
                actions = {
                    when {
                        list == DeviceList.Favorites || (list == null && tab == DeskTab.Devices) ->
                            TextButton(onClick = { adding = true }) { Text(stringResource(R.string.desk_add)) }
                        list == DeviceList.Recent && uiState.recentDevices.any { it.lastUsedMs > 0 } ->
                            TextButton(onClick = onClearRecents) { Text(stringResource(R.string.clear)) }
                        list == null && tab == DeskTab.Share -> StatusDotPill(uiState.serverOnline, uiState.engineRunning)
                    }
                },
            )
        },
        bottomBar = { if (list == null) DeskNavigation(tab) { tab = it } },
    ) { innerPadding ->
        key(tab, list) {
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

                if (list != null || tab == DeskTab.Devices) {
                    val rows = when (list) {
                        DeviceList.Favorites -> uiState.recentDevices.filter { it.favorite }
                        DeviceList.Recent -> uiState.recentDevices.filter { it.lastUsedMs > 0 }.sortedByDescending { it.lastUsedMs }
                        null -> uiState.recentDevices.filter { it.target.length == 9 }
                    }
                    if (rows.isEmpty()) item {
                        when (list) {
                            DeviceList.Recent -> EmptyDeviceList(R.string.desk_empty_history, R.string.desk_empty_history_hint, Icons.Rounded.History)
                            DeviceList.Favorites -> EmptyDeviceList(R.string.desk_empty_favorites, R.string.desk_empty_favorites_hint, Icons.Rounded.Star) { adding = true }
                            null -> EmptyDeviceList(R.string.desk_empty_devices, R.string.desk_empty_favorites_hint, Icons.Rounded.Devices) { adding = true }
                        }
                    }
                    items(rows, key = { it.target }) { device ->
                        if (tab == DeskTab.Devices && list == null) {
                            DeviceTile(device, enabled = !uiState.isConnecting) {
                                onSelectRecent(device)
                                tab = DeskTab.Assist
                            }
                        } else RecentDeviceRow(device, enabled = !uiState.isConnecting,
                            onSelect = { onSelectRecent(device); list = null; tab = DeskTab.Assist },
                            onQuickConnect = { onConnectRecent(device) },
                            onToggleFavorite = { onToggleFavorite(device.target) },
                            onRemove = { onRemoveRecent(device.target) })
                    }
                } else if (tab == DeskTab.Share) {
                    item(key = "status_banner") {
                        ConnectionStatusBanner(
                            uiState = uiState,
                            onRefresh = onRefreshDeviceInfo,
                            onCopyDeviceId = {
                                val raw = uiState.deviceInfo.deviceId.trim()
                                if (raw.isNotEmpty()) {
                                    clipboard.setText(AnnotatedString(raw))
                                    onCopiedFeedback(context.getString(R.string.device_id))
                                }
                            },
                            onCopyShareInfo = {
                                val parts = buildList {
                                    val id = uiState.deviceInfo.deviceId.trim()
                                    if (id.isNotEmpty()) add(context.getString(R.string.device_id_value, id))
                                    val code = uiState.pairingCode.trim()
                                    if (code.isNotEmpty()) add(context.getString(R.string.pairing_code_value, code))
                                }
                                if (parts.isNotEmpty()) {
                                    clipboard.setText(AnnotatedString(parts.joinToString("\n")))
                                    onCopiedFeedback(context.getString(R.string.connection_info))
                                }
                            },
                        )
                    }
                    item(key = "host_control_card") {
                        AllowRemoteControlCard(
                            uiState = uiState,
                            onToggleHostMode = onToggleHostMode,
                            onRefreshPairingCode = onRefreshPairingCode,
                            onCopyPairingCode = {
                                val code = uiState.pairingCode.trim()
                                if (code.isNotEmpty()) {
                                    clipboard.setText(AnnotatedString(code))
                                    onCopiedFeedback(context.getString(R.string.pairing_code))
                                }
                            },
                            onRequestMediaProjection = onRequestMediaProjection,
                            onOpenAccessibilitySettings = onOpenAccessibilitySettings,
                        )
                    }
                } else if (tab == DeskTab.Assist) {
                    item(key = "control_remote_card") {
                        ControlRemoteCard(
                            uiState = uiState,
                            onTargetInputChanged = onTargetInputChanged,
                            onPasswordChanged = onPasswordChanged,
                            onViewOnlyChanged = onViewOnlyChanged,
                            onConnectClicked = onConnectClicked,
                            onCancelConnectClicked = onCancelConnectClicked,
                            onOpenList = { list = it },
                        )
                    }
                } else {
                    item {
                        Surface(shape = MaterialTheme.shapes.medium, color = MaterialTheme.colorScheme.surface) {
                            Row(Modifier.fillMaxWidth().padding(20.dp), verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(14.dp)) {
                                Image(painterResource(R.drawable.nyadesk_logo), stringResource(R.string.app_name), Modifier.size(48.dp))
                                Column {
                                    Text(uiState.deviceInfo.name.ifBlank { stringResource(R.string.desk_local) }, style = MaterialTheme.typography.titleMedium)
                                    Text(stringResource(R.string.device_id_value, uiState.formattedDeviceId), style = MaterialTheme.typography.bodySmall)
                                }
                            }
                        }
                    }
                    item { DeskMenuRow(R.string.desk_favorites, Icons.Rounded.Star) { list = DeviceList.Favorites } }
                    item { DeskMenuRow(R.string.desk_recent, Icons.Rounded.History) { list = DeviceList.Recent } }
                    item { DeskMenuRow(R.string.settings, Icons.Rounded.Settings, onOpenSettings) }
                }
                item(key = "bottom_spacer") {
                    Spacer(modifier = Modifier.height(12.dp))
                }
            }
        }
    }
}
