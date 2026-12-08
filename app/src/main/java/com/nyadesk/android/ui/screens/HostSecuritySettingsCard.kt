package com.nyadesk.android.ui.screens

import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Security
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import com.nyadesk.android.R
import com.nyadesk.android.ui.theme.NyaDeskTheme
import com.nyadesk.android.ui.viewmodel.SettingsFormState

@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
internal fun HostSecuritySettingsCard(form: SettingsFormState, onUpdateForm: ((SettingsFormState) -> SettingsFormState) -> Unit) {
    val extended = NyaDeskTheme.extendedColors
    SettingsCard(
        icon = Icons.Rounded.Security,
        title = stringResource(R.string.host_security),
        subtitle = stringResource(R.string.security_summary),
    ) {
        SettingsSwitchRow(
            title = stringResource(R.string.auto_accept),
            subtitle = stringResource(R.string.auto_accept_summary),
            checked = form.autoAccept,
            onCheckedChange = { auto -> onUpdateForm { it.copy(autoAccept = auto) } },
        )

        HorizontalDivider(color = extended.cardBorder)

        HostPairingSettings(form.pairing) { pairing -> onUpdateForm { it.copy(pairing = pairing) } }

        HorizontalDivider(color = extended.cardBorder)

        SettingsSwitchRow(
            title = stringResource(R.string.allow_input),
            subtitle = stringResource(R.string.allow_input_summary),
            checked = form.allowControl,
            onCheckedChange = { allow -> onUpdateForm { it.copy(allowControl = allow) } },
        )
    }
}
