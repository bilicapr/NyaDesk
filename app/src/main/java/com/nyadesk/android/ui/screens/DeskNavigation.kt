package com.nyadesk.android.ui.screens

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ScreenShare
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.unit.dp
import com.nyadesk.android.R
import com.nyadesk.android.domain.devices.TargetInputKind
import com.nyadesk.android.domain.devices.classifyTargetInput

internal enum class DeskTab(val label: Int, val title: Int, val icon: ImageVector) {
    Devices(R.string.desk_devices, R.string.desk_devices_title, Icons.Rounded.Devices),
    Share(R.string.desk_share, R.string.desk_share_title, Icons.AutoMirrored.Rounded.ScreenShare),
    Assist(R.string.desk_assist, R.string.desk_assist_title, Icons.Rounded.TouchApp),
    Me(R.string.desk_mine, R.string.desk_mine, Icons.Rounded.Person),
}

internal enum class DeviceList(val title: Int) {
    Recent(R.string.desk_recent), Favorites(R.string.desk_favorites),
}

@Composable
internal fun DeskNavigation(selected: DeskTab, onSelect: (DeskTab) -> Unit) {
    NavigationBar(containerColor = MaterialTheme.colorScheme.surface, tonalElevation = 0.dp) {
        DeskTab.entries.forEach { tab ->
            NavigationBarItem(
                selected = selected == tab, onClick = { onSelect(tab) },
                icon = { Icon(tab.icon, contentDescription = null) },
                label = { Text(stringResource(tab.label), maxLines = 1) },
                colors = NavigationBarItemDefaults.colors(
                    selectedIconColor = MaterialTheme.colorScheme.primary,
                    selectedTextColor = MaterialTheme.colorScheme.primary,
                    indicatorColor = MaterialTheme.colorScheme.primaryContainer,
                ),
            )
        }
    }
}

@Composable
internal fun EmptyDeviceList(title: Int, hint: Int, icon: ImageVector, onAdd: (() -> Unit)? = null) {
    Surface(shape = MaterialTheme.shapes.medium, color = MaterialTheme.colorScheme.surface) {
        Column(Modifier.fillMaxWidth().padding(24.dp), verticalArrangement = Arrangement.spacedBy(8.dp),
            horizontalAlignment = Alignment.CenterHorizontally) {
            Icon(icon, null, tint = MaterialTheme.colorScheme.primary)
            Text(stringResource(title), style = MaterialTheme.typography.titleMedium)
            Text(stringResource(hint), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            if (onAdd != null) TextButton(onClick = onAdd) { Text(stringResource(R.string.desk_add_favorite)) }
        }
    }
}

@Composable
internal fun DeskMenuRow(label: Int, icon: ImageVector, onClick: () -> Unit) {
    Surface(onClick = onClick, shape = MaterialTheme.shapes.small, color = MaterialTheme.colorScheme.surface) {
        Row(Modifier.fillMaxWidth().padding(16.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Icon(icon, null, tint = MaterialTheme.colorScheme.primary)
            Text(stringResource(label), Modifier.weight(1f))
            Icon(Icons.AutoMirrored.Rounded.KeyboardArrowRight, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun AddFavoriteSheet(onDismiss: () -> Unit, onAdd: (String, String) -> Unit) {
    var target by rememberSaveable { mutableStateOf("") }
    var alias by rememberSaveable { mutableStateOf("") }
    val valid = classifyTargetInput(target) == TargetInputKind.DEVICE_ID
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true),
        containerColor = MaterialTheme.colorScheme.surface) {
        Column(Modifier.fillMaxWidth().imePadding().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(stringResource(R.string.desk_add_favorite), Modifier.weight(1f), style = MaterialTheme.typography.titleLarge)
                TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) }
            }
            OutlinedTextField(target, { target = it }, Modifier.fillMaxWidth(), singleLine = true,
                label = { Text(stringResource(R.string.device_id)) },
                supportingText = { Text(stringResource(R.string.desk_favorite_hint)) },
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Characters, autoCorrectEnabled = false))
            OutlinedTextField(alias, { alias = it.take(40) }, Modifier.fillMaxWidth(), singleLine = true,
                label = { Text(stringResource(R.string.desk_alias)) })
            Button(onClick = { onAdd(target, alias); onDismiss() }, enabled = valid,
                shape = MaterialTheme.shapes.small, modifier = Modifier.fillMaxWidth()) { Text(stringResource(R.string.desk_add)) }
            Spacer(Modifier.height(12.dp))
        }
    }
}
