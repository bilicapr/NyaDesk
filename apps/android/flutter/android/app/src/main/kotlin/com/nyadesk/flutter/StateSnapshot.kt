package com.nyadesk.flutter

import android.content.Context
import com.nyadesk.android.AppLanguage
import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.domain.appearance.ThemeMode
import com.nyadesk.android.domain.devices.PairingMode
import com.nyadesk.android.ui.viewmodel.NyaDeskUiState
import com.nyadesk.android.ui.viewmodel.SettingsFormState

internal fun encodeState(
    s: NyaDeskUiState,
    context: Context,
    version: String,
    theme: ThemeMode,
    inPip: Boolean,
): Map<String, Any?> {
    val c = s.controllerState
    val h = s.hostState
    val f = s.settingsForm
    return mapOf(
        "platform" to "android", "canShare" to true, "version" to version,
        "inPip" to inPip,
        "engineRunning" to s.engineRunning, "serverOnline" to s.serverOnline, "statusError" to s.statusError,
        "device" to mapOf("id" to s.deviceInfo.deviceId, "name" to s.deviceInfo.name),
        "pairingCode" to s.activePairingCode, "pairingRemaining" to s.pairingRemainingSec,
        "refreshingPairing" to s.isRefreshingPairing, "connecting" to s.isConnecting,
        "controller" to controllerSnapshot(c),
        "host" to mapOf(
            "enabled" to h.enabled, "capture" to h.mediaProjectionGranted, "accessibility" to h.accessibilityEnabled,
            "incoming" to h.pendingIncoming?.let {
                mapOf("sessionId" to it.sessionId, "deviceId" to it.fromDeviceId, "name" to it.fromName,
                    "platform" to it.fromPlatform, "ip" to it.fromPublicIp, "verified" to it.hasPairingCode,
                    "allowControl" to it.allowControl)
            },
            "viewers" to h.activeViewers.map {
                mapOf("sessionId" to it.sessionId, "deviceId" to it.peerDeviceId, "name" to it.peerName,
                    "control" to it.permission.control, "transport" to it.transport)
            },
        ),
        "recents" to s.recentDevices.map {
            mapOf("target" to it.target, "label" to it.label, "alias" to it.alias,
                "favorite" to it.favorite, "lastUsed" to it.lastUsedMs, "mode" to it.lastMode)
        },
        "settings" to mapOf(
            "serverUrl" to f.serverUrl, "stun" to f.stunServersText, "relayUrl" to f.relayUrl,
            "enableRelay" to f.enableRelay, "allowInsecureHttp" to f.allowInsecureHttp,
            "autoAccept" to f.autoAccept, "allowControl" to f.allowControl, "resolution" to f.resolution,
            "codec" to f.codec, "fps" to f.fps, "bitrateKbps" to f.bitrateKbps,
            "pairingMode" to f.pairing.mode.wireValue, "pairingCustomCode" to f.pairing.customCode,
        ),
        "theme" to theme.name.lowercase(java.util.Locale.ROOT),
        "language" to AppLanguage.selected(context).substringBefore(','),
    )
}

internal fun controllerSnapshot(c: ControllerSessionState): Map<String, Any?> = mapOf(
    "sessionId" to c.sessionId, "deviceId" to c.peerDeviceId, "label" to c.peerLabel,
    "peerPlatform" to c.peerPlatform,
    "state" to c.connectionState, "transport" to c.transport, "rtt" to c.rttMs,
    "view" to c.permission.view, "control" to c.permission.control,
    "width" to c.videoWidth, "height" to c.videoHeight, "codec" to c.codecName,
    "videoReady" to c.videoReady, "decodeFps" to c.decodeFps,
    "touchMode" to if (c.touchMode.name == "TOUCHPAD") "trackpad" else "direct",
    "clipboardSync" to c.clipboardSyncEnabled,
    "error" to c.errorMessage,
)

internal fun applySetting(form: SettingsFormState, key: String, value: Any): SettingsFormState = when (key) {
    "serverUrl" -> form.copy(serverUrl = value as String)
    "stun" -> form.copy(stunServersText = value as String)
    "relayUrl" -> form.copy(relayUrl = value as String)
    "enableRelay" -> form.copy(enableRelay = value as Boolean)
    "allowInsecureHttp" -> form.copy(allowInsecureHttp = value as Boolean)
    "autoAccept" -> form.copy(autoAccept = value as Boolean)
    "allowControl" -> form.copy(allowControl = value as Boolean)
    "resolution" -> form.copy(resolution = value as String)
    "codec" -> form.copy(codec = value as String)
    "fps" -> form.copy(fps = value as Int)
    "bitrateKbps" -> form.copy(bitrateKbps = value as Int)
    "pairingMode" -> form.copy(pairing = form.pairing.copy(mode = PairingMode.fromWire(value as String)))
    "pairingCustomCode" -> form.copy(pairing = form.pairing.copy(customCode = value as String))
    else -> throw IllegalArgumentException("Unknown setting: $key")
}
