package com.nyadesk.android.core

import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * Clean Kotlin contract abstracting the embedded Go `nyadesk-net` engine.
 *
 * Implementations simultaneously support both `ui` (controller) and `host` (be-controlled) roles
 * inside a single Android process.
 */
interface NetTransport {
    val isRunning: StateFlow<Boolean>
    val deviceStatus: StateFlow<DeviceStatusEvent>

    // Event streams
    val events: SharedFlow<NetEvent>
    val sessionStates: SharedFlow<SessionStateEvent>
    val sessionPermissions: SharedFlow<SessionPermissionEvent>
    val incomingSessions: SharedFlow<IncomingSessionEvent>
    val sessionApproved: SharedFlow<SessionApprovedEvent>
    val sessionStats: SharedFlow<SessionStatsEvent>
    val netFeedback: SharedFlow<NetFeedbackEvent>
    val sessionControls: SharedFlow<SessionControlEvent>
    val pairingUpdates: SharedFlow<PairingInfo>

    // Data plane streams
    /** Inbound decoded-header video frames received by the controller (`ui`) role. */
    val inboundVideoFrames: SharedFlow<VideoFrame>

    /** Inbound input events received by the host (`host`) role from remote controllers. */
    val inboundInputEvents: SharedFlow<InputEnvelope>

    // Engine lifecycle
    suspend fun start(dataDir: String, deviceName: String): Result<DeviceInfo>
    suspend fun stop()
    fun notifyNetworkChanged()

    // JSON-RPC control methods (protocol.md §2.1)
    suspend fun deviceInfo(): Result<DeviceInfo>
    suspend fun createPairing(): Result<PairingInfo>
    suspend fun joinPairing(code: String, password: String? = null): Result<PairingLookupResult>
    suspend fun connect(request: ConnectRequest): Result<String>
    suspend fun acceptSession(sessionId: String, allow: SessionPermission): Result<Unit>
    suspend fun rejectSession(sessionId: String, reason: String): Result<Unit>
    suspend fun closeSession(sessionId: String): Result<Unit>
    suspend fun sendControl(sessionId: String, action: ControlAction): Result<Unit>
    suspend fun updateSettings(update: SettingsUpdate): Result<Unit>

    // High-throughput data plane
    /** Sends an input event from controller (`ui`) role to remote host. */
    fun sendInput(sessionId: String, event: InputEvent): Boolean

    /** Sends an encoded video frame from host (`host`) role to remote controller. */
    fun sendVideoFrame(frame: VideoFrame): Boolean = sendVideoFrameRaw(frame.toBytes())

    /** Zero-copy fast path accepting a pre-encoded 30-byte header + NAL access unit packet. */
    fun sendVideoFrameRaw(rawPacket: ByteArray): Boolean

    /**
     * Marks the local `ui`/`host` role active in the engine. The engine starts
     * with the `ui` role active; the `host` role must be activated when screen
     * sharing starts, otherwise incoming offers are rejected as "host
     * unavailable" and the host-side session flow never runs.
     */
    fun setRoleActive(role: String, active: Boolean)
}

/**
 * Fallback stub [NetTransport] used in tests or when the native Go bridge library is unavailable.
 */
class StubNetTransport : NetTransport {
    private val _isRunning = MutableStateFlow(false)
    override val isRunning: StateFlow<Boolean> = _isRunning.asStateFlow()

    private val _deviceStatus = MutableStateFlow(DeviceStatusEvent(online = false, error = "Native net engine not loaded"))
    override val deviceStatus: StateFlow<DeviceStatusEvent> = _deviceStatus.asStateFlow()

    private val _events = MutableSharedFlow<NetEvent>(extraBufferCapacity = 32)
    override val events: SharedFlow<NetEvent> = _events.asSharedFlow()

    private val _sessionStates = MutableSharedFlow<SessionStateEvent>(extraBufferCapacity = 16)
    override val sessionStates: SharedFlow<SessionStateEvent> = _sessionStates.asSharedFlow()

    private val _sessionPermissions = MutableSharedFlow<SessionPermissionEvent>(extraBufferCapacity = 16)
    override val sessionPermissions: SharedFlow<SessionPermissionEvent> = _sessionPermissions.asSharedFlow()

    private val _incomingSessions = MutableSharedFlow<IncomingSessionEvent>(extraBufferCapacity = 16)
    override val incomingSessions: SharedFlow<IncomingSessionEvent> = _incomingSessions.asSharedFlow()

    private val _sessionApproved = MutableSharedFlow<SessionApprovedEvent>(extraBufferCapacity = 16)
    override val sessionApproved: SharedFlow<SessionApprovedEvent> = _sessionApproved.asSharedFlow()

    private val _sessionStats = MutableSharedFlow<SessionStatsEvent>(extraBufferCapacity = 16)
    override val sessionStats: SharedFlow<SessionStatsEvent> = _sessionStats.asSharedFlow()

    private val _netFeedback = MutableSharedFlow<NetFeedbackEvent>(extraBufferCapacity = 16)
    override val netFeedback: SharedFlow<NetFeedbackEvent> = _netFeedback.asSharedFlow()

    private val _sessionControls = MutableSharedFlow<SessionControlEvent>(extraBufferCapacity = 16)
    override val sessionControls: SharedFlow<SessionControlEvent> = _sessionControls.asSharedFlow()

    private val _pairingUpdates = MutableSharedFlow<PairingInfo>(extraBufferCapacity = 8)
    override val pairingUpdates: SharedFlow<PairingInfo> = _pairingUpdates.asSharedFlow()

    private val _inboundVideoFrames = MutableSharedFlow<VideoFrame>(extraBufferCapacity = 4)
    override val inboundVideoFrames: SharedFlow<VideoFrame> = _inboundVideoFrames.asSharedFlow()

    private val _inboundInputEvents = MutableSharedFlow<InputEnvelope>(extraBufferCapacity = 32)
    override val inboundInputEvents: SharedFlow<InputEnvelope> = _inboundInputEvents.asSharedFlow()

    private fun unavailable(): Result<Nothing> =
        Result.failure(IllegalStateException("Go NetTransport bridge is not initialized"))

    override suspend fun start(dataDir: String, deviceName: String): Result<DeviceInfo> = unavailable()
    override suspend fun stop() { _isRunning.value = false }
    override fun notifyNetworkChanged() {}
    override suspend fun deviceInfo(): Result<DeviceInfo> = unavailable()
    override suspend fun createPairing(): Result<PairingInfo> = unavailable()
    override suspend fun joinPairing(code: String, password: String?): Result<PairingLookupResult> = unavailable()
    override suspend fun connect(request: ConnectRequest): Result<String> = unavailable()
    override suspend fun acceptSession(sessionId: String, allow: SessionPermission): Result<Unit> = unavailable()
    override suspend fun rejectSession(sessionId: String, reason: String): Result<Unit> = unavailable()
    override suspend fun closeSession(sessionId: String): Result<Unit> = unavailable()
    override suspend fun sendControl(sessionId: String, action: ControlAction): Result<Unit> = unavailable()
    override suspend fun updateSettings(update: SettingsUpdate): Result<Unit> = unavailable()
    override fun sendInput(sessionId: String, event: InputEvent): Boolean = false
    override fun sendVideoFrameRaw(rawPacket: ByteArray): Boolean = false
    override fun setRoleActive(role: String, active: Boolean) {}
}
