package com.nyadesk.android.ui.viewmodel

import androidx.compose.runtime.Immutable
import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.DeviceInfo
import com.nyadesk.android.core.HostSessionState
import com.nyadesk.android.domain.devices.PairingMode
import com.nyadesk.android.domain.devices.PairingSettings
import com.nyadesk.android.domain.devices.RecentDevice
import com.nyadesk.android.domain.devices.TargetInputKind
import com.nyadesk.android.domain.devices.classifyTargetInput
import com.nyadesk.android.domain.devices.formatDeviceId

@Immutable
data class SettingsFormState(
    val serverUrl: String = "",
    val stunServersText: String = "",
    val enableRelay: Boolean = true,
    val relayUrl: String = "",
    val allowInsecureHttp: Boolean = false,
    val autoAccept: Boolean = false,
    val allowControl: Boolean = true,
    val pairing: PairingSettings = PairingSettings(),
    val fps: Int = 60,
    val bitrateKbps: Int = 8000,
    val resolution: String = "auto",
    val codec: String = "h264",
) {
    companion object {
        fun fromDeviceInfo(info: DeviceInfo): SettingsFormState = SettingsFormState(
            serverUrl = info.serverUrl,
            stunServersText = info.stun.joinToString("\n"),
            enableRelay = info.enableRelay,
            relayUrl = info.relayUrl,
            allowInsecureHttp = info.allowInsecureHttp,
            autoAccept = info.autoAccept,
            allowControl = info.allowControl,
            pairing = PairingSettings(PairingMode.fromWire(info.pairingMode), info.pairingCustomCode),
            fps = info.fps.coerceIn(1, 240),
            bitrateKbps = info.bitrateKbps.coerceIn(500, 500_000),
            resolution = info.resolution.ifBlank { "auto" },
            codec = info.codec.ifBlank { "h264" },
        )
    }
}

@Immutable
data class NyaDeskUiState(
    val engineRunning: Boolean = false,
    val serverOnline: Boolean = false,
    val statusError: String? = null,
    val deviceInfo: DeviceInfo = DeviceInfo(),
    val pairingCode: String = "",
    val pairingExpiresAtMs: Long = 0L,
    val pairingRemainingSec: Long = 0L,
    val isRefreshingPairing: Boolean = false,
    val recentDevices: List<RecentDevice> = emptyList(),
    val controllerState: ControllerSessionState = ControllerSessionState(),
    val hostState: HostSessionState = HostSessionState(),
    val isConnecting: Boolean = false,
    val connectTargetInput: String = "",
    val connectPassword: String = "",
    val connectViewOnly: Boolean = false,
    val lastConnectTarget: String = "",
    val lastConnectPassword: String = "",
    val lastConnectViewOnly: Boolean = false,
    val settingsForm: SettingsFormState = SettingsFormState(),
) {
    val targetInputKind: TargetInputKind
        get() = classifyTargetInput(connectTargetInput)

    val activePairingCode: String?
        get() = pairingCode.takeIf { it.isNotEmpty() && serverOnline &&
            (pairingExpiresAtMs <= 0L || pairingRemainingSec > 0L) }

    val formattedDeviceId: String
        get() = formatDeviceId(deviceInfo.deviceId)
}

sealed interface UiEffect {
    data class Snackbar(val message: String, val isError: Boolean = false) : UiEffect
    data object RequestMediaProjection : UiEffect
}

fun formatCountdown(seconds: Long): String {
    val clamped = seconds.coerceAtLeast(0L)
    val mins = clamped / 60
    val secs = clamped % 60
    return "%d:%02d".format(mins, secs)
}
