package com.nyadesk.android.ui.screens

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Cloud
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nyadesk.android.R
import com.nyadesk.android.ui.theme.MonoTelemetry
import com.nyadesk.android.ui.theme.NyaDeskTheme
import com.nyadesk.android.ui.viewmodel.validEndpoint
import com.nyadesk.android.ui.viewmodel.SettingsFormState

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
internal fun NetworkSettingsCard(form: SettingsFormState, onUpdateForm: ((SettingsFormState) -> SettingsFormState) -> Unit) {
    val invalidServer = !validEndpoint(form.serverUrl, optional = false)
    val invalidRelay = !validEndpoint(form.relayUrl, optional = true)
    val extended = NyaDeskTheme.extendedColors
    SettingsCard(
        icon = Icons.Rounded.Cloud,
        title = stringResource(R.string.network_title),
        subtitle = stringResource(R.string.network_summary),
    ) {
        OutlinedTextField(
            isError = invalidServer,
            supportingText = if (invalidServer) { { Text(stringResource(R.string.endpoint_error)) } } else null,
            value = form.serverUrl,
            onValueChange = { url -> onUpdateForm { it.copy(serverUrl = url) } },
            modifier = Modifier.fillMaxWidth(),
            singleLine = true,
            label = { Text(stringResource(R.string.signaling_url)) },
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
            label = { Text(stringResource(R.string.stun_servers)) },
            placeholder = { Text("stun.cloudflare.com:3478") },
            textStyle = MonoTelemetry.copy(fontSize = 13.sp),
            shape = MaterialTheme.shapes.small,
        )

        HorizontalDivider(color = extended.cardBorder)

        SettingsSwitchRow(
            title = stringResource(R.string.relay_fallback),
            subtitle = stringResource(R.string.relay_summary),
            checked = form.enableRelay,
            onCheckedChange = { enabled -> onUpdateForm { it.copy(enableRelay = enabled) } },
        )

        AnimatedVisibility(visible = form.enableRelay) {
            OutlinedTextField(
                isError = invalidRelay,
                supportingText = if (invalidRelay) { { Text(stringResource(R.string.endpoint_error)) } } else null,
                value = form.relayUrl,
                onValueChange = { url -> onUpdateForm { it.copy(relayUrl = url) } },
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(top = 6.dp),
                singleLine = true,
                label = { Text(stringResource(R.string.relay_url)) },
                placeholder = { Text(stringResource(R.string.relay_url_hint)) },
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                shape = MaterialTheme.shapes.small,
            )
        }

        HorizontalDivider(color = extended.cardBorder)

        SettingsSwitchRow(
            title = stringResource(R.string.insecure_http),
            subtitle = stringResource(R.string.insecure_summary),
            checked = form.allowInsecureHttp,
            onCheckedChange = { allow -> onUpdateForm { it.copy(allowInsecureHttp = allow) } },
        )
    }
}
