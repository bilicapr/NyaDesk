package com.nyadesk.android.core

import android.content.Intent
import android.view.Surface
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

enum class TouchInputMode {
    DIRECT_TOUCH,
    TOUCHPAD,
}

data class ControllerSessionState(
    val sessionId: String? = null,
    val peerDeviceId: String = "",
    val peerLabel: String = "",
    /** Peer operating system reported by `session.state`; empty for older peers. */
    val peerPlatform: String = "",
    val connectionState: String = STATE_IDLE,
    val transport: String = SessionStateEvent.TRANSPORT_QUIC,
    val remoteAddr: String? = null,
    val rttMs: Double = 0.0,
    val permission: SessionPermission = SessionPermission(view = false, control = false),
    val videoWidth: Int = 0,
    val videoHeight: Int = 0,
    val decodeFps: Float = 0f,
    val codecName: String = "H.264",
    val touchMode: TouchInputMode = TouchInputMode.DIRECT_TOUCH,
    /** User preference; clipboard traffic is only exchanged while [canControl]. */
    val clipboardSyncEnabled: Boolean = true,
    val errorMessage: String? = null,
    val recoverable: Boolean = false,
    val videoReady: Boolean = false,
) {
    val isActive: Boolean
        get() = sessionId != null &&
            connectionState != STATE_IDLE &&
            connectionState != SessionStateEvent.STATE_CLOSED &&
            connectionState != SessionStateEvent.STATE_FAILED

    val isConnected: Boolean
        get() = connectionState == SessionStateEvent.STATE_CONNECTED

    val canView: Boolean
        get() = isConnected && permission.view

    val canControl: Boolean
        get() = canView && permission.control

    companion object {
        const val STATE_IDLE = "idle"
    }
}

/**
 * Shared contract implemented by `com.nyadesk.android.controller` and consumed by `com.nyadesk.android.ui`.
 */
interface ControllerSessionManager {
    val state: StateFlow<ControllerSessionState>

    suspend fun connect(
        request: ConnectRequest,
        peerLabel: String = request.deviceId,
    ): Result<String>

    suspend fun connectByPairingCode(
        code: String,
        password: String? = null,
        mode: String = ConnectRequest.MODE_CONTROL,
    ): Result<String>

    suspend fun disconnect()

    fun attachSurface(surface: Surface, expectedSessionId: String? = null): Boolean
    fun detachSurface(expectedSessionId: String? = null)

    /**
     * Detaches only when [surface] is the one currently attached. Activity/engine
     * recreation can dispose a stale platform view after a newer surface is bound;
     * the stale view must not tear the new surface down.
     */
    fun detachSurfaceIfCurrent(surface: Surface, expectedSessionId: String? = null) {
        detachSurface(expectedSessionId)
    }

    fun setTouchMode(mode: TouchInputMode, expectedSessionId: String? = null)

    /** Toggles text clipboard mirroring with the remote host (requires control permission). */
    fun setClipboardSync(enabled: Boolean)

    fun sendInput(event: InputEvent, expectedSessionId: String? = null)
    fun sendText(text: String, expectedSessionId: String? = null)
    fun sendKeyCombo(hidCodes: List<Int>, expectedSessionId: String? = null)
    fun releaseAllInputs(expectedSessionId: String? = null)

    suspend fun requestForceIdr(expectedSessionId: String? = null): Result<Unit>
    suspend fun requestMonitorPower(off: Boolean, expectedSessionId: String? = null): Result<Unit>
    suspend fun requestQuality(
        resolution: String? = null,
        codec: String? = null,
        fps: Int? = null,
        bitrateKbps: Int? = null,
        expectedSessionId: String? = null,
    ): Result<Unit>

    fun close()
}

data class ActiveHostViewer(
    val sessionId: String,
    val peerDeviceId: String,
    val peerName: String = "",
    val peerPlatform: String = "",
    val permission: SessionPermission = SessionPermission(view = true, control = false),
    val transport: String = SessionStateEvent.TRANSPORT_QUIC,
    val rttMs: Double = 0.0,
)

data class HostSessionState(
    val enabled: Boolean = false,
    val mediaProjectionGranted: Boolean = false,
    val accessibilityEnabled: Boolean = false,
    val activeViewers: List<ActiveHostViewer> = emptyList(),
    val pendingIncoming: IncomingSessionEvent? = null,
    val currentBitrateKbps: Int = 8000,
    val currentFps: Int = 60,
    val lastError: String? = null,
)

/**
 * Shared contract implemented by `com.nyadesk.android.host` and consumed by `com.nyadesk.android.ui`.
 */
interface HostSessionManager {
    val state: StateFlow<HostSessionState>

    fun onMediaProjectionResult(resultCode: Int, data: Intent)
    fun disableHost()
    fun updateAccessibilityStatus(enabled: Boolean)

    suspend fun approveIncoming(sessionId: String, allowControl: Boolean): Result<Unit>
    suspend fun rejectIncoming(sessionId: String, reason: String = "Rejected by user"): Result<Unit>
    suspend fun kickSession(sessionId: String): Result<Unit>

    fun close()
}

class StubControllerSessionManager : ControllerSessionManager {
    private val _state = MutableStateFlow(ControllerSessionState())
    override val state: StateFlow<ControllerSessionState> = _state.asStateFlow()

    override suspend fun connect(request: ConnectRequest, peerLabel: String): Result<String> =
        Result.failure(IllegalStateException("ControllerSessionManager not wired"))

    override suspend fun connectByPairingCode(code: String, password: String?, mode: String): Result<String> =
        Result.failure(IllegalStateException("ControllerSessionManager not wired"))

    override suspend fun disconnect() {
        _state.value = ControllerSessionState()
    }

    override fun attachSurface(surface: Surface, expectedSessionId: String?): Boolean = false
    override fun detachSurface(expectedSessionId: String?) {}
    override fun setTouchMode(mode: TouchInputMode, expectedSessionId: String?) {
        _state.value = _state.value.copy(touchMode = mode)
    }

    override fun setClipboardSync(enabled: Boolean) {
        _state.value = _state.value.copy(clipboardSyncEnabled = enabled)
    }

    override fun sendInput(event: InputEvent, expectedSessionId: String?) {}
    override fun sendText(text: String, expectedSessionId: String?) {}
    override fun sendKeyCombo(hidCodes: List<Int>, expectedSessionId: String?) {}
    override fun releaseAllInputs(expectedSessionId: String?) {}
    override suspend fun requestForceIdr(expectedSessionId: String?): Result<Unit> =
        Result.failure(IllegalStateException("ControllerSessionManager not wired"))
    override suspend fun requestMonitorPower(off: Boolean, expectedSessionId: String?): Result<Unit> =
        Result.failure(IllegalStateException("ControllerSessionManager not wired"))
    override suspend fun requestQuality(
        resolution: String?,
        codec: String?,
        fps: Int?,
        bitrateKbps: Int?,
        expectedSessionId: String?,
    ): Result<Unit> = Result.failure(IllegalStateException("ControllerSessionManager not wired"))
    override fun close() {}
}

class StubHostSessionManager : HostSessionManager {
    private val _state = MutableStateFlow(HostSessionState())
    override val state: StateFlow<HostSessionState> = _state.asStateFlow()

    override fun onMediaProjectionResult(resultCode: Int, data: Intent) {}
    override fun disableHost() {
        _state.value = _state.value.copy(enabled = false, mediaProjectionGranted = false)
    }

    override fun updateAccessibilityStatus(enabled: Boolean) {
        _state.value = _state.value.copy(accessibilityEnabled = enabled)
    }

    override suspend fun approveIncoming(sessionId: String, allowControl: Boolean): Result<Unit> =
        Result.failure(IllegalStateException("HostSessionManager not wired"))

    override suspend fun rejectIncoming(sessionId: String, reason: String): Result<Unit> =
        Result.failure(IllegalStateException("HostSessionManager not wired"))

    override suspend fun kickSession(sessionId: String): Result<Unit> =
        Result.failure(IllegalStateException("HostSessionManager not wired"))

    override fun close() {}
}
