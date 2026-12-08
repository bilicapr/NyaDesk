package com.nyadesk.android.ui.screens

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.PlayArrow
import androidx.compose.material.icons.rounded.TouchApp
import androidx.compose.material.icons.rounded.Tune
import androidx.compose.material.icons.rounded.Visibility
import androidx.compose.material.icons.rounded.VisibilityOff
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconToggleButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nyadesk.android.R
import com.nyadesk.android.ui.theme.MonoTelemetry
import com.nyadesk.android.ui.theme.NyaDeskTheme
import com.nyadesk.android.ui.viewmodel.NyaDeskUiState
import com.nyadesk.android.domain.devices.TargetInputKind

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ControlRemoteCard(
    uiState: NyaDeskUiState,
    onTargetInputChanged: (String) -> Unit,
    onPasswordChanged: (String) -> Unit,
    onViewOnlyChanged: (Boolean) -> Unit,
    onConnectClicked: () -> Unit,
    onCancelConnectClicked: () -> Unit,
    onOpenList: (DeviceList) -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    var optionsExpanded by rememberSaveable { mutableStateOf(false) }
    var passwordVisible by rememberSaveable { mutableStateOf(false) }

    val inputKind = uiState.targetInputKind
    val canSubmit = inputKind == TargetInputKind.DEVICE_ID || inputKind == TargetInputKind.PAIRING_CODE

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
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(stringResource(R.string.control_remote), Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                IconToggleButton(checked = optionsExpanded, onCheckedChange = { optionsExpanded = it }) {
                    Icon(Icons.Rounded.Tune, stringResource(R.string.desk_options), tint = MaterialTheme.colorScheme.primary)
                }
            }
            Text(stringResource(R.string.enter_target), style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant)

            // Device ID / Pairing Code input
            OutlinedTextField(
                colors = OutlinedTextFieldDefaults.colors(
                    unfocusedContainerColor = MaterialTheme.colorScheme.surfaceContainer,
                    unfocusedBorderColor = Color.Transparent,
                ),
                value = uiState.connectTargetInput,
                onValueChange = onTargetInputChanged,
                modifier = Modifier.fillMaxWidth(),
                enabled = !uiState.isConnecting,
                singleLine = true,
                label = { Text(stringResource(R.string.target_label)) },
                placeholder = { Text(stringResource(R.string.target_example)) },
                textStyle = MonoTelemetry.copy(fontSize = 15.sp),
                trailingIcon = {
                    if (uiState.connectTargetInput.isNotEmpty() && !uiState.isConnecting) {
                        IconButton(onClick = { onTargetInputChanged("") }) {
                            Icon(Icons.Rounded.Close, contentDescription = stringResource(R.string.clear))
                        }
                    }
                },
                isError = inputKind == TargetInputKind.INVALID,
                supportingText = {
                    Text(stringResource(if (inputKind == TargetInputKind.INVALID) R.string.invalid_target else R.string.target_hint))
                },
                keyboardOptions = KeyboardOptions(
                    capitalization = KeyboardCapitalization.None,
                    autoCorrectEnabled = false,
                    imeAction = ImeAction.Go,
                ),
                keyboardActions = KeyboardActions(
                    onGo = {
                        if (canSubmit && !uiState.isConnecting) onConnectClicked()
                    },
                ),
                shape = MaterialTheme.shapes.small,
            )

            AnimatedVisibility(visible = optionsExpanded) {
                Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                    OutlinedTextField(
                        value = uiState.connectPassword,
                        onValueChange = onPasswordChanged,
                        modifier = Modifier.fillMaxWidth(),
                        enabled = !uiState.isConnecting,
                        singleLine = true,
                        label = { Text(stringResource(R.string.session_password)) },
                        visualTransformation = if (passwordVisible) VisualTransformation.None else PasswordVisualTransformation(),
                        keyboardOptions = KeyboardOptions(
                            keyboardType = KeyboardType.Password,
                            imeAction = ImeAction.Done,
                        ),
                        trailingIcon = {
                            IconButton(onClick = { passwordVisible = !passwordVisible }) {
                                Icon(
                                    imageVector = if (passwordVisible) Icons.Rounded.VisibilityOff else Icons.Rounded.Visibility,
                                    contentDescription = if (passwordVisible) stringResource(R.string.hide_password) else stringResource(R.string.show_password),
                                )
                            }
                        },
                        shape = MaterialTheme.shapes.small,
                    )
                    // View-only vs Full-Control Segmented Toggle
                    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                        SegmentedButton(
                            selected = !uiState.connectViewOnly,
                            onClick = { onViewOnlyChanged(false) },
                            enabled = !uiState.isConnecting,
                            shape = SegmentedButtonDefaults.itemShape(index = 0, count = 2),
                            icon = {
                                Icon(
                                    imageVector = Icons.Rounded.TouchApp,
                                    contentDescription = null,
                                    modifier = Modifier.size(16.dp),
                                )
                            },
                        ) {
                            Text(stringResource(R.string.full_control))
                        }
                        SegmentedButton(
                            selected = uiState.connectViewOnly,
                            onClick = { onViewOnlyChanged(true) },
                            enabled = !uiState.isConnecting,
                            shape = SegmentedButtonDefaults.itemShape(index = 1, count = 2),
                            icon = {
                                Icon(
                                    imageVector = Icons.Rounded.Visibility,
                                    contentDescription = null,
                                    modifier = Modifier.size(16.dp),
                                )
                            },
                        ) {
                            Text(stringResource(R.string.view_only))
                        }
                    }
                }
            }

            // Connect / Cancel CTA
            if (uiState.isConnecting) {
                Button(
                    onClick = onCancelConnectClicked,
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(48.dp),
                    shape = MaterialTheme.shapes.small,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = extended.danger,
                        contentColor = Color.White,
                    ),
                ) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(18.dp),
                        strokeWidth = 2.dp,
                        color = Color.White,
                    )
                    Spacer(modifier = Modifier.width(10.dp))
                    Text(stringResource(R.string.cancel_connect))
                }
            } else {
                Button(
                    onClick = onConnectClicked,
                    enabled = canSubmit,
                    colors = ButtonDefaults.buttonColors(
                        disabledContainerColor = MaterialTheme.colorScheme.primary.copy(alpha = 0.20f),
                        disabledContentColor = MaterialTheme.colorScheme.onSurfaceVariant,
                    ),
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(48.dp),
                    shape = MaterialTheme.shapes.small,
                ) {
                    Icon(
                        imageVector = Icons.Rounded.PlayArrow,
                        contentDescription = null,
                        modifier = Modifier.size(20.dp),
                    )
                    Spacer(modifier = Modifier.width(6.dp))
                    Text(
                        text = if (inputKind == TargetInputKind.PAIRING_CODE) stringResource(R.string.join_code)
                        else stringResource(R.string.desk_start),
                    )
                }
            }

            HorizontalDivider(color = extended.cardBorder)
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceEvenly) {
                TextButton(onClick = { onOpenList(DeviceList.Recent) }) { Text(stringResource(R.string.desk_recent)) }
                TextButton(onClick = { onOpenList(DeviceList.Favorites) }) { Text(stringResource(R.string.desk_favorites)) }
            }
        }
    }
}
