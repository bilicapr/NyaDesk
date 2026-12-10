package com.nyadesk.android.core

import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/**
 * Shared [Json] instance configured for NyaDesk Protocol v0.2 JSON-RPC & events.
 */
@OptIn(ExperimentalSerializationApi::class)
val ProtocolJson: Json = Json {
    ignoreUnknownKeys = true
    encodeDefaults = true
    explicitNulls = false
    coerceInputValues = true
}

/**
 * Helper for converting between decimal session ID strings (JSON control/input streams)
 * and 64-bit unsigned session IDs (30-byte binary video frame headers).
 */
object SessionIdCodec {
    /**
     * Parses a canonical non-zero decimal u64 session ID string without leading zeros or signs,
     * matching NyaDesk Protocol v0.2 §4 and `NyaDesk/net/internal/session/state.go:parseID`.
     */
    fun parseU64(sessionId: String): ULong? =
        sessionId.toULongOrNull()?.takeIf { it != 0UL && it.toString() == sessionId }

    fun formatU64(id: ULong): String = id.toString()
}

@Serializable
data class ProtocolError(
    val code: String = "",
    val message: String = "",
)

@Serializable
data class DeviceInfo(
    @SerialName("device_id")
    val deviceId: String = "",
    val name: String = "",
    val platform: String = "android",
    val version: String = "",
    @SerialName("server_url")
    val serverUrl: String = "",
    val stun: List<String> = emptyList(),
    @SerialName("auto_accept")
    val autoAccept: Boolean = false,
    @SerialName("allow_control")
    val allowControl: Boolean = true,
    val fps: Int = 60,
    @SerialName("bitrate_kbps")
    val bitrateKbps: Int = 8000,
    val resolution: String = "auto",
    val codec: String = "h264",
    @SerialName("allow_insecure_http")
    val allowInsecureHttp: Boolean = false,
    @SerialName("enable_relay")
    val enableRelay: Boolean = true,
    @SerialName("relay_url")
    val relayUrl: String = "",
    @SerialName("pairing_code")
    val pairingCode: String = "",
    @SerialName("pairing_expires_at")
    val pairingExpiresAt: Long = 0L,
    @SerialName("pairing_refresh")
    val pairingRefresh: String = "after_session",
    @SerialName("pairing_mode")
    val pairingMode: String = "temporary",
    @SerialName("pairing_custom_code")
    val pairingCustomCode: String = "",
    @SerialName("server_connected")
    val serverConnected: Boolean = false,
)

@Serializable
data class PairingInfo(
    val code: String = "",
    @SerialName("expires_at")
    val expiresAt: Long = 0L,
)

@Serializable
data class PairingLookupResult(
    @SerialName("device_id")
    val deviceId: String,
    val fingerprint: String = "",
    val online: Boolean = true,
)

@Serializable
data class SessionPermission(
    val view: Boolean = true,
    val control: Boolean = false,
)

@Serializable
data class ConnectRequest(
    @SerialName("device_id")
    val deviceId: String,
    val password: String? = null,
    @SerialName("pairing_code")
    val pairingCode: String? = null,
    val mode: String = MODE_CONTROL,
) {
    companion object {
        const val MODE_VIEW = "view"
        const val MODE_CONTROL = "control"
    }
}

@Serializable
data class SessionStateEvent(
    @SerialName("session_id")
    val sessionId: String,
    val role: String = "",
    val state: String,
    val transport: String = TRANSPORT_QUIC,
    val addr: String? = null,
    @SerialName("peer_platform")
    val peerPlatform: String = "",
    val error: ProtocolError? = null,
    val recoverable: Boolean = false,
) {
    val isTerminal: Boolean
        get() = state == STATE_CLOSED || state == STATE_FAILED

    companion object {
        const val STATE_CONNECTING = "connecting"
        const val STATE_AUTHORIZING = "authorizing"
        const val STATE_CONNECTED = "connected"
        const val STATE_CLOSED = "closed"
        const val STATE_FAILED = "failed"

        const val TRANSPORT_QUIC = "quic"
        const val TRANSPORT_RELAY = "relay"

        const val ROLE_UI = "ui"
        const val ROLE_HOST = "host"
    }
}

@Serializable
data class SessionPermissionEvent(
    @SerialName("session_id")
    val sessionId: String,
    val view: Boolean = true,
    val control: Boolean = false,
) {
    fun toPermission(): SessionPermission = SessionPermission(view = view, control = control)
}

@Serializable
data class IncomingSessionEvent(
    @SerialName("session_id")
    val sessionId: String,
    @SerialName("from_device_id")
    val fromDeviceId: String,
    @SerialName("from_name")
    val fromName: String = "",
    @SerialName("from_platform")
    val fromPlatform: String = "",
    @SerialName("from_public_ip")
    val fromPublicIp: String = "",
    val fingerprint: String = "",
    @SerialName("auto_accept")
    val autoAccept: Boolean = false,
    @SerialName("requires_approval")
    val requiresApproval: Boolean = true,
    @SerialName("has_pairing_code")
    val hasPairingCode: Boolean = false,
    @SerialName("allow_control")
    val allowControl: Boolean = true,
    val fps: Int = 60,
    @SerialName("bitrate_kbps")
    val bitrateKbps: Int = 8000,
    val resolution: String = "auto",
    val codec: String = "h264",
)

@Serializable
data class SessionApprovedEvent(
    @SerialName("session_id")
    val sessionId: String,
    val allow: SessionPermission = SessionPermission(view = true, control = false),
)

@Serializable
data class SessionStatsEvent(
    @SerialName("session_id")
    val sessionId: String,
    @SerialName("rtt_ms")
    val rttMs: Double = 0.0,
    val addr: String? = null,
    val transport: String? = null,
)

@Serializable
data class NetFeedbackEvent(
    @SerialName("session_id")
    val sessionId: String,
    @SerialName("rtt_ms")
    val rttMs: Double = 0.0,
    @SerialName("write_ms")
    val writeMs: Double = 0.0,
    @SerialName("video_queue_len")
    val videoQueueLen: Int = 0,
    val dropped: Long = 0L,
    val congested: Boolean = false,
)

@Serializable
data class ControlAction(
    val action: String,
    val resolution: String? = null,
    val codec: String? = null,
    val fps: Int? = null,
    @SerialName("bitrate_kbps")
    val bitrateKbps: Int? = null,
    val screen: Int? = null,
    val text: String? = null,
    val enabled: Boolean? = null,
    val off: Boolean? = null,
) {
    companion object {
        const val ACTION_FORCE_IDR = "force_idr"
        const val ACTION_QUALITY = "quality"
        const val ACTION_SET_QUALITY = "set_quality"
        const val ACTION_SWITCH_SCREEN = "switch_screen"
        const val ACTION_LOCK_SCREEN = "lock_screen"
        const val ACTION_CLIPBOARD = "clipboard"
        const val ACTION_CLIPBOARD_SYNC = "clipboard_sync"
        const val ACTION_MONITOR_POWER = "monitor_power"

        fun forceIdr(): ControlAction = ControlAction(action = ACTION_FORCE_IDR)

        fun clipboard(text: String): ControlAction =
            ControlAction(action = ACTION_CLIPBOARD, text = text)

        fun clipboardSync(enabled: Boolean): ControlAction =
            ControlAction(action = ACTION_CLIPBOARD_SYNC, enabled = enabled)

        fun monitorPower(off: Boolean): ControlAction =
            ControlAction(action = ACTION_MONITOR_POWER, off = off)
    }
}

@Serializable
data class SessionControlEvent(
    @SerialName("session_id")
    val sessionId: String,
    val action: String,
    val resolution: String? = null,
    val codec: String? = null,
    val fps: Int? = null,
    @SerialName("bitrate_kbps")
    val bitrateKbps: Int? = null,
    val screen: Int? = null,
    val text: String? = null,
    val enabled: Boolean? = null,
)

@Serializable
data class SettingsUpdate(
    @SerialName("server_url")
    val serverUrl: String? = null,
    val stun: List<String>? = null,
    @SerialName("auto_accept")
    val autoAccept: Boolean? = null,
    @SerialName("allow_control")
    val allowControl: Boolean? = null,
    val fps: Int? = null,
    @SerialName("bitrate_kbps")
    val bitrateKbps: Int? = null,
    val resolution: String? = null,
    val codec: String? = null,
    @SerialName("allow_insecure_http")
    val allowInsecureHttp: Boolean? = null,
    @SerialName("enable_relay")
    val enableRelay: Boolean? = null,
    @SerialName("relay_url")
    val relayUrl: String? = null,
    @SerialName("pairing_refresh")
    val pairingRefresh: String? = null,
    @SerialName("pairing_mode")
    val pairingMode: String? = null,
    @SerialName("pairing_custom_code")
    val pairingCustomCode: String? = null,
)

@Serializable
data class DeviceStatusEvent(
    val online: Boolean = false,
    val error: String? = null,
)

@Serializable
data class DeviceOnlineEvent(
    @SerialName("device_id")
    val deviceId: String,
    val online: Boolean,
)

/**
 * Unified typed stream of control events emitted by the embedded Go `nyadesk-net` engine.
 */
sealed interface NetEvent {
    data class SessionState(val event: SessionStateEvent) : NetEvent
    data class SessionPermission(val event: SessionPermissionEvent) : NetEvent
    data class IncomingSession(val event: IncomingSessionEvent) : NetEvent
    data class SessionApproved(val event: SessionApprovedEvent) : NetEvent
    data class SessionStats(val event: SessionStatsEvent) : NetEvent
    data class NetFeedback(val event: NetFeedbackEvent) : NetEvent
    data class SessionControl(val event: SessionControlEvent) : NetEvent
    data class PairingUpdated(val info: PairingInfo) : NetEvent
    data class DeviceStatus(val event: DeviceStatusEvent) : NetEvent
    data class DeviceOnline(val event: DeviceOnlineEvent) : NetEvent
    data object NetworkChanged : NetEvent
    data class Error(val error: ProtocolError) : NetEvent
}
