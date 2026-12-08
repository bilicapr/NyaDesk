package com.nyadesk.android.ui.screens

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material.icons.rounded.VisibilityOff
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import com.nyadesk.android.R
import com.nyadesk.android.domain.devices.PairingMode
import com.nyadesk.android.domain.devices.PairingSettings

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun HostPairingSettings(settings: PairingSettings, onChange: (PairingSettings) -> Unit) {
    var revealed by remember { mutableStateOf(false) }
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(stringResource(R.string.pairing_mode), style = MaterialTheme.typography.titleSmall)
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            PairingMode.entries.forEach { mode ->
                val label = when (mode) {
                    PairingMode.TEMPORARY -> R.string.pairing_temporary
                    PairingMode.CUSTOM -> R.string.pairing_custom
                }
                FilterChip(
                    selected = settings.mode == mode,
                    onClick = {
                        revealed = false
                        onChange(settings.copy(mode = mode))
                    },
                    label = { Text(stringResource(label)) },
                )
            }
        }
        if (settings.mode == PairingMode.CUSTOM) {
            OutlinedTextField(
                value = settings.customCode,
                onValueChange = { onChange(settings.copy(customCode = it.take(64).trim())) },
                modifier = Modifier.fillMaxWidth(),
                singleLine = true,
                label = { Text(stringResource(R.string.pairing_custom)) },
                isError = settings.customCode.isNotEmpty() && !settings.canApply,
                supportingText = { Text(stringResource(R.string.pairing_custom_hint)) },
                visualTransformation = if (revealed) VisualTransformation.None else PasswordVisualTransformation(),
                keyboardOptions = KeyboardOptions(
                    capitalization = KeyboardCapitalization.None,
                    autoCorrectEnabled = false,
                    keyboardType = KeyboardType.Password,
                ),
                trailingIcon = {
                    IconButton(onClick = { revealed = !revealed }) {
                        Icon(
                            if (revealed) Icons.Rounded.VisibilityOff else Icons.Rounded.Visibility,
                            stringResource(if (revealed) R.string.hide_code else R.string.show_code),
                        )
                    }
                },
                shape = MaterialTheme.shapes.small,
            )
        }
    }
}
