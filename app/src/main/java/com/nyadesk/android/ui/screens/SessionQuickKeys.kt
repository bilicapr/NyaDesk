package com.nyadesk.android.ui.screens

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.nyadesk.android.R
import com.nyadesk.android.core.HidKeyMap
import com.nyadesk.android.ui.theme.MonoTelemetry
import com.nyadesk.android.ui.theme.NyaDeskTheme

@Composable
internal fun QuickKeyBar(
    ctrlLatched: Boolean,
    altLatched: Boolean,
    winLatched: Boolean,
    onTapKey: (Int) -> Unit,
    onToggleCtrl: () -> Unit,
    onToggleAlt: () -> Unit,
    onToggleWin: () -> Unit,
    onSendCombo: (List<Int>) -> Unit,
    onHideBar: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors

    Surface(
        shape = RoundedCornerShape(14.dp),
        color = extended.hudSurface,
        border = BorderStroke(1.dp, extended.hudBorder),
    ) {
        LazyRow(
            contentPadding = PaddingValues(horizontal = 8.dp, vertical = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            item(key = "key_esc") {
                QuickKeyChip(label = "Esc", active = false) { onTapKey(HidKeyMap.HID_ESC) }
            }
            item(key = "key_tab") {
                QuickKeyChip(label = "Tab", active = false) { onTapKey(HidKeyMap.HID_TAB) }
            }
            item(key = "key_ctrl") {
                QuickKeyChip(label = "Ctrl", active = ctrlLatched, onClick = onToggleCtrl)
            }
            item(key = "key_alt") {
                QuickKeyChip(label = "Alt", active = altLatched, onClick = onToggleAlt)
            }
            item(key = "key_win") {
                QuickKeyChip(label = "Win", active = winLatched, onClick = onToggleWin)
            }
            item(key = "key_del") {
                QuickKeyChip(label = "Del", active = false) { onTapKey(HidKeyMap.HID_DELETE) }
            }
            item(key = "key_cad") {
                QuickKeyChip(
                    label = "Ctrl+Alt+Del",
                    active = false,
                    accent = true,
                ) {
                    onSendCombo(
                        listOf(
                            HidKeyMap.HID_LEFT_CTRL,
                            HidKeyMap.HID_LEFT_ALT,
                            HidKeyMap.HID_DELETE,
                        )
                    )
                }
            }
            item(key = "key_alt_tab") {
                QuickKeyChip(label = "Alt+Tab", active = false) {
                    onSendCombo(listOf(HidKeyMap.HID_LEFT_ALT, HidKeyMap.HID_TAB))
                }
            }
            item(key = "key_alt_f4") {
                QuickKeyChip(label = "Alt+F4", active = false) {
                    onSendCombo(listOf(HidKeyMap.HID_LEFT_ALT, HidKeyMap.HID_F4))
                }
            }
            item(key = "key_hide") {
                IconButton(
                    onClick = onHideBar,
                    modifier = Modifier.size(30.dp),
                ) {
                    Icon(
                        imageVector = Icons.Rounded.Close,
                        contentDescription = stringResource(R.string.hide_keys),
                        tint = extended.hudOnSurfaceMuted,
                        modifier = Modifier.size(16.dp),
                    )
                }
            }
        }
    }
}

@Composable
private fun QuickKeyChip(
    label: String,
    active: Boolean,
    accent: Boolean = false,
    onClick: () -> Unit,
) {
    val extended = NyaDeskTheme.extendedColors
    val bg = when {
        active -> MaterialTheme.colorScheme.primary
        accent -> extended.danger.copy(alpha = 0.25f)
        else -> Color.White.copy(alpha = 0.10f)
    }
    val fg = when {
        active -> MaterialTheme.colorScheme.onPrimary
        accent -> Color(0xFFFCA5A5)
        else -> extended.hudOnSurface
    }

    Surface(
        onClick = onClick,
        shape = RoundedCornerShape(8.dp),
        color = bg,
        contentColor = fg,
        border = if (active) null else BorderStroke(1.dp, Color.White.copy(alpha = 0.12f)),
    ) {
        Text(
            text = label,
            modifier = Modifier.padding(horizontal = 11.dp, vertical = 6.dp),
            style = MonoTelemetry.copy(fontSize = 12.sp),
            color = fg,
        )
    }
}
