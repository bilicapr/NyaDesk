package com.nyadesk.android.ui.screens

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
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
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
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

    var group by rememberSaveable { mutableStateOf(0) }
    val groups = listOf(R.string.key_group_common, R.string.key_group_shortcuts, R.string.key_group_function, R.string.key_group_navigation)
    Surface(shape = RoundedCornerShape(14.dp), color = extended.hudSurface, border = BorderStroke(1.dp, extended.hudBorder)) {
        Column {
            Row(verticalAlignment = Alignment.CenterVertically) {
                LazyRow(Modifier.weight(1f), contentPadding = PaddingValues(6.dp), horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    items(groups.size) { i -> QuickKeyChip(stringResource(groups[i]), active = group == i) { group = i } }
                }
                IconButton(onClick = onHideBar) {
                    Icon(Icons.Rounded.Close, stringResource(R.string.hide_keys), tint = extended.hudOnSurfaceMuted)
                }
            }
            LazyRow(contentPadding = PaddingValues(horizontal = 8.dp, vertical = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically) {
                when (group) {
                    0 -> {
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
                        item { QuickKeyChip("Enter", false) { onTapKey(HidKeyMap.HID_ENTER) } }
                    }
                    1 -> {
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
                        for ((label, key) in listOf("Ctrl+C" to HidKeyMap.HID_C, "Ctrl+V" to HidKeyMap.HID_V, "Ctrl+Z" to HidKeyMap.HID_Z)) {
                            item(key = label) { QuickKeyChip(label, false) { onSendCombo(listOf(HidKeyMap.HID_LEFT_CTRL, key)) } }
                        }
                    }
                    2 -> items(12) { n -> QuickKeyChip("F${n + 1}", false) { onTapKey(HidKeyMap.HID_F1 + n) } }
                    3 -> for ((label, code) in listOf("←" to HidKeyMap.HID_LEFT, "↑" to HidKeyMap.HID_UP,
                        "↓" to HidKeyMap.HID_DOWN, "→" to HidKeyMap.HID_RIGHT, "Home" to HidKeyMap.HID_HOME,
                        "End" to HidKeyMap.HID_END, "PgUp" to HidKeyMap.HID_PAGE_UP, "PgDn" to HidKeyMap.HID_PAGE_DOWN)) {
                        item(key = label) { QuickKeyChip(label, false) { onTapKey(code) } }
                    }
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
