package com.nyadesk.android.net

import android.content.Context
import android.util.Log
import com.nyadesk.android.controller.AudioPlayer
import com.nyadesk.android.core.ConnectRequest
import com.nyadesk.android.core.ControlAction
import com.nyadesk.android.core.DeviceInfo
import com.nyadesk.android.core.DeviceOnlineEvent
import com.nyadesk.android.core.DeviceStatusEvent
import com.nyadesk.android.core.IncomingSessionEvent
import com.nyadesk.android.core.InputEnvelope
import com.nyadesk.android.core.InputEvent
import com.nyadesk.android.core.NetEvent
import com.nyadesk.android.core.NetFeedbackEvent
import com.nyadesk.android.core.NetTransport
import com.nyadesk.android.core.PairingInfo
import com.nyadesk.android.core.PairingLookupResult
import com.nyadesk.android.core.ProtocolError
import com.nyadesk.android.core.ProtocolJson
import com.nyadesk.android.core.SessionApprovedEvent
import com.nyadesk.android.core.SessionControlEvent
import com.nyadesk.android.core.SessionPermission
import com.nyadesk.android.core.SessionPermissionEvent
import com.nyadesk.android.core.SessionStateEvent
import com.nyadesk.android.core.SessionStatsEvent
import com.nyadesk.android.core.SettingsUpdate
import com.nyadesk.android.core.VideoFrame
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicLong

/**
 * Alias preserving compatibility with references to `GoNyaNetBridge`.
 */
typealias GoNyaNetBridge = GoNetTransport

/**
 * Exception wrapping a structured NyaDesk protocol error returned by the Go engine.
 */
class ProtocolException(
    val protocolError: ProtocolError,
) : Exception(
    if (protocolError.code.isNotBlank()) {
        "${protocolError.code}: ${protocolError.message}"
    } else {
        protocolError.message.ifBlank { "NyaDesk protocol error" }
    },
)

/**
 * Production [NetTransport] implementation backed by the embedded Go `nyadesk-net`
 * library (`libnyadesk_net.so`) via thin JNI wrapper (`libnyadesk_jni.so`).
 *
 * Supports both `ui` (controller) and `host` (be-controlled) roles simultaneously
 * inside the Android process and wires [AndroidNetworkMonitor] for automatic
 * STUN invalidation & signaling reconnect on Wi-Fi / cellular handovers.
 */
class GoNetTransport internal constructor(
    private val backend: NativeBackend,
    private val networkMonitor: AndroidNetworkMonitor?,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : NetTransport, FileTransferTransport {

    /**
     * Public constructor invoked by [com.nyadesk.android.core.AppContainer].
     */
    constructor(context: Context) : this(
        backend = NativeNetBridge,
        networkMonitor = null,
        ioDispatcher = Dispatchers.IO,
    ) {
        this.ownedNetworkMonitor = AndroidNetworkMonitor(
            context = context,
            onNetworkChanged = ::notifyNetworkChanged,
        )
    }

    private var ownedNetworkMonitor: AndroidNetworkMonitor? = networkMonitor

    private val lifecycleMutex = Mutex()
    private val nativeHandle = AtomicLong(0L)

    private val _isRunning = MutableStateFlow(false)
    override val isRunning: StateFlow<Boolean> = _isRunning.asStateFlow()

    private val _deviceStatus = MutableStateFlow(DeviceStatusEvent(online = false))
    override val deviceStatus: StateFlow<DeviceStatusEvent> = _deviceStatus.asStateFlow()

    private val _events = MutableSharedFlow<NetEvent>(
        extraBufferCapacity = 64,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    override val events: SharedFlow<NetEvent> = _events.asSharedFlow()

    private val _sessionStates = MutableSharedFlow<SessionStateEvent>(
        extraBufferCapacity = 32,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    override val sessionStates: SharedFlow<SessionStateEvent> = _sessionStates.asSharedFlow()

    private val _sessionPermissions = MutableSharedFlow<SessionPermissionEvent>(
        extraBufferCapacity = 16,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    override val sessionPermissions: SharedFlow<SessionPermissionEvent> = _sessionPermissions.asSharedFlow()

    private val _incomingSessions = MutableSharedFlow<IncomingSessionEvent>(
        extraBufferCapacity = 16,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    override val incomingSessions: SharedFlow<IncomingSessionEvent> = _incomingSessions.asSharedFlow()

    private val _sessionApproved = MutableSharedFlow<SessionApprovedEvent>(
        extraBufferCapacity = 16,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    override val sessionApproved: SharedFlow<SessionApprovedEvent> = _sessionApproved.asSharedFlow()

    private val _sessionStats = MutableSharedFlow<SessionStatsEvent>(
        extraBufferCapacity = 16,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    override val sessionStats: SharedFlow<SessionStatsEvent> = _sessionStats.asSharedFlow()

    private val _netFeedback = MutableSharedFlow<NetFeedbackEvent>(
        extraBufferCapacity = 16,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    override val netFeedback: SharedFlow<NetFeedbackEvent> = _netFeedback.asSharedFlow()

    private val _sessionControls = MutableSharedFlow<SessionControlEvent>(
        extraBufferCapacity = 32,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    override val sessionControls: SharedFlow<SessionControlEvent> = _sessionControls.asSharedFlow()

    private val _pairingUpdates = MutableSharedFlow<PairingInfo>(
        extraBufferCapacity = 8,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    override val pairingUpdates: SharedFlow<PairingInfo> = _pairingUpdates.asSharedFlow()

    // Bounded with SUSPEND so tryEmit returns false when the controller decoder lags,
    // allowing us to immediately notify Go to await the next IDR and request force_idr.
    private val _inboundVideoFrames = MutableSharedFlow<VideoFrame>(
        extraBufferCapacity = 8,
        onBufferOverflow = BufferOverflow.SUSPEND,
    )
    override val inboundVideoFrames: SharedFlow<VideoFrame> = _inboundVideoFrames.asSharedFlow()

    private val _inboundInputEvents = MutableSharedFlow<InputEnvelope>(
        extraBufferCapacity = 64,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    override val inboundInputEvents: SharedFlow<InputEnvelope> = _inboundInputEvents.asSharedFlow()

    private val nativeCallback = object : NativeNetCallback {
        override fun onNativeEvent(role: String, event: String, dataJsonUtf8: ByteArray) {
            handleNativeEvent(role, event, dataJsonUtf8.decodeToString())
        }

        override fun onNativeVideoFrame(rawFrame: ByteArray) {
            if (rawFrame.size < VideoFrame.HEADER_SIZE) return
            val frame = runCatching { VideoFrame.parse(rawFrame) }.getOrNull() ?: return
            if (!_inboundVideoFrames.tryEmit(frame)) {
                val h = nativeHandle.get()
                if (h != 0L) {
                    backend.notifyVideoDropped(h, rawFrame)
                }
            }
        }

        override fun onNativeInputEvent(inputJsonUtf8: ByteArray) {
            val jsonStr = inputJsonUtf8.decodeToString()
            val envelope = runCatching { InputEnvelope.fromJson(jsonStr) }.getOrElse { err ->
                Log.w(TAG, "Failed to decode inbound input event: ${err.message}")
                return
            }
            _inboundInputEvents.tryEmit(envelope)
        }
    }

    // Runs on a Go dispatcher thread: stay allocation-light and never block.
    private val nativeAudioCallback = object : NativeAudioCallback {
        override fun onNativeAudio(pcm: ByteArray, sampleRate: Int, channels: Int) {
            AudioPlayer.shared().onPcm(pcm, sampleRate, channels)
        }
    }

    @Volatile
    private var fileListener: FileTransferListener? = null

    // Runs on a Go dispatcher thread; the listener queues the event for its worker.
    private val nativeFileCallback = object : NativeFileCallback {
        override fun onNativeFileEvent(sessionId: Long, action: String, payloadJsonUtf8: ByteArray) {
            fileListener?.onFileEvent(sessionId, action, payloadJsonUtf8)
        }
    }

    override suspend fun start(dataDir: String, deviceName: String): Result<DeviceInfo> =
        lifecycleMutex.withLock {
            if (nativeHandle.get() != 0L) {
                return deviceInfo()
            }
            val startResult = withContext(ioDispatcher) {
                runCatching {
                    val cfg = NativeStartConfig(
                        dataDir = dataDir,
                        deviceName = deviceName,
                        platform = "android",
                        friendlyPlatform = "Android",
                    )
                    val cfgBytes = ProtocolJson.encodeToString(NativeStartConfig.serializer(), cfg)
                        .encodeToByteArray()
                    val h = backend.start(cfgBytes, nativeCallback)
                    check(h != 0L) { "Native nyadesk_start returned null handle" }
                    backend.setAudioCallback(h, nativeAudioCallback)
                    backend.setFileCallback(h, nativeFileCallback)
                    nativeHandle.set(h)
                    _isRunning.value = true
                }
            }
            if (startResult.isFailure) {
                val err = startResult.exceptionOrNull()
                _isRunning.value = false
                _deviceStatus.value = DeviceStatusEvent(online = false, error = err?.message)
                return Result.failure(err ?: IllegalStateException("Failed to start Go engine"))
            }
            ownedNetworkMonitor?.start()
            deviceInfo()
        }

    override suspend fun stop() {
        lifecycleMutex.withLock {
            ownedNetworkMonitor?.stop()
            val h = nativeHandle.getAndSet(0L)
            if (h != 0L) {
                withContext(ioDispatcher) {
                    runCatching { backend.stop(h) }
                        .onFailure { Log.w(TAG, "Error stopping Go engine: ${it.message}") }
                }
                AudioPlayer.shared().clearQueue()
            }
            _isRunning.value = false
            _deviceStatus.value = DeviceStatusEvent(online = false)
        }
    }

    override fun notifyNetworkChanged() {
        val h = nativeHandle.get()
        if (h != 0L) {
            backend.notifyNetworkChanged(h)
        }
    }

    /**
     * Marks the given role (`"ui"` or `"host"`) active/inactive in the Go engine.
     * For example, setting `"host"` inactive immediately closes active host sessions.
     */
    override fun setRoleActive(role: String, active: Boolean) {
        val h = nativeHandle.get()
        if (h != 0L) {
            backend.setRoleActive(h, role, active)
        }
    }

    override suspend fun deviceInfo(): Result<DeviceInfo> =
        callRpc(ROLE_UI, "device.info", "{}", DeviceInfo.serializer())

    override suspend fun createPairing(): Result<PairingInfo> =
        callRpc(ROLE_UI, "pairing.create", "{}", PairingInfo.serializer())

    override suspend fun joinPairing(code: String, password: String?): Result<PairingLookupResult> {
        val params = ProtocolJson.encodeToString(
            PairingJoinParams.serializer(),
            PairingJoinParams(code = code, password = password),
        )
        return callRpc(ROLE_UI, "pairing.join", params, PairingLookupResult.serializer())
    }

    override suspend fun connect(request: ConnectRequest): Result<String> {
        val params = ProtocolJson.encodeToString(ConnectRequest.serializer(), request)
        return callRpc(ROLE_UI, "session.connect", params, ConnectResult.serializer())
            .map { it.sessionId }
    }

    override suspend fun acceptSession(sessionId: String, allow: SessionPermission): Result<Unit> {
        val params = ProtocolJson.encodeToString(
            SessionAcceptParams.serializer(),
            SessionAcceptParams(sessionId = sessionId, allow = allow),
        )
        return callRpcUnit(ROLE_UI, "session.accept", params)
    }

    override suspend fun rejectSession(sessionId: String, reason: String): Result<Unit> {
        val params = ProtocolJson.encodeToString(
            SessionRejectParams.serializer(),
            SessionRejectParams(sessionId = sessionId, reason = reason),
        )
        return callRpcUnit(ROLE_UI, "session.reject", params)
    }

    override suspend fun closeSession(sessionId: String): Result<Unit> {
        val params = ProtocolJson.encodeToString(
            SessionIdParams.serializer(),
            SessionIdParams(sessionId = sessionId),
        )
        // Empty role allows Go to locate and close either a "ui" or "host" session.
        return callRpcUnit("", "session.close", params)
    }

    override suspend fun sendControl(sessionId: String, action: ControlAction): Result<Unit> {
        val params = ProtocolJson.encodeToString(
            SessionControlParams.serializer(),
            SessionControlParams(
                sessionId = sessionId,
                action = action.action,
                resolution = action.resolution,
                codec = action.codec,
                fps = action.fps,
                bitrateKbps = action.bitrateKbps,
                screen = action.screen,
                text = action.text,
                enabled = action.enabled,
                off = action.off,
            ),
        )
        return callRpcUnit("", "session.control", params)
    }

    override suspend fun updateSettings(update: SettingsUpdate): Result<Unit> {
        val params = ProtocolJson.encodeToString(SettingsUpdate.serializer(), update)
        return callRpcUnit(ROLE_UI, "settings.update", params)
    }

    override fun sendInput(sessionId: String, event: InputEvent): Boolean {
        val h = nativeHandle.get()
        if (h == 0L) return false
        val payload = event.toEnvelopeJson(sessionId).encodeToByteArray()
        return backend.sendInput(h, payload)
    }

    override fun sendVideoFrameRaw(rawPacket: ByteArray): Boolean {
        val h = nativeHandle.get()
        if (h == 0L || rawPacket.size < VideoFrame.HEADER_SIZE) return false
        return backend.sendVideoFrame(h, rawPacket, 0, rawPacket.size)
    }

    /**
     * Zero-pin direct [ByteBuffer] video frame TX fast path for hardware `MediaCodec` encoders.
     */
    fun sendVideoFrameDirect(buffer: ByteBuffer, offset: Int, length: Int): Boolean {
        val h = nativeHandle.get()
        if (h == 0L || !buffer.isDirect || length < VideoFrame.HEADER_SIZE) return false
        return backend.sendVideoFrameDirect(h, buffer, offset, length)
    }

    override fun setFileListener(listener: FileTransferListener?) {
        fileListener = listener
    }

    override fun fileSendBegin(
        transferId: String,
        name: String,
        size: Long,
        sha256Hex: String,
    ): Boolean {
        val h = nativeHandle.get()
        if (h == 0L) return false
        return backend.fileSendBegin(h, transferId, name, size, sha256Hex)
    }

    override fun fileSendChunk(data: ByteArray, length: Int): Boolean {
        val h = nativeHandle.get()
        if (h == 0L || length <= 0 || length > data.size) return false
        return backend.fileSendChunk(h, data, length)
    }

    override fun fileSendEnd(): Boolean {
        val h = nativeHandle.get()
        if (h == 0L) return false
        return backend.fileSendEnd(h)
    }

    override fun fileSendCancel(): Boolean {
        val h = nativeHandle.get()
        if (h == 0L) return false
        return backend.fileSendCancel(h)
    }

    private suspend fun <T> callRpc(
        role: String,
        method: String,
        paramsJson: String,
        resultSerializer: KSerializer<T>,
    ): Result<T> = withContext(ioDispatcher) {
        val h = nativeHandle.get()
        if (h == 0L) {
            return@withContext Result.failure(
                ProtocolException(ProtocolError("DEVICE_OFFLINE", "Go net engine is not running")),
            )
        }
        val raw = backend.call(h, role, method, paramsJson.encodeToByteArray())
            ?: return@withContext Result.failure(
                ProtocolException(ProtocolError("DEVICE_OFFLINE", "Native RPC returned null")),
            )
        val rawStr = raw.decodeToString()
        runCatching {
            val env = ProtocolJson.decodeFromString(RpcEnvelope.serializer(), rawStr)
            if (!env.ok) {
                throw ProtocolException(env.error ?: ProtocolError("SIGNAL_REJECTED", "RPC $method failed"))
            }
            val resultElem = env.result ?: JsonObject(emptyMap())
            ProtocolJson.decodeFromJsonElement(resultSerializer, resultElem)
        }
    }

    private suspend fun callRpcUnit(
        role: String,
        method: String,
        paramsJson: String,
    ): Result<Unit> = withContext(ioDispatcher) {
        val h = nativeHandle.get()
        if (h == 0L) {
            return@withContext Result.failure(
                ProtocolException(ProtocolError("DEVICE_OFFLINE", "Go net engine is not running")),
            )
        }
        val raw = backend.call(h, role, method, paramsJson.encodeToByteArray())
            ?: return@withContext Result.failure(
                ProtocolException(ProtocolError("DEVICE_OFFLINE", "Native RPC returned null")),
            )
        val rawStr = raw.decodeToString()
        runCatching {
            val env = ProtocolJson.decodeFromString(RpcEnvelope.serializer(), rawStr)
            if (!env.ok) {
                throw ProtocolException(env.error ?: ProtocolError("SIGNAL_REJECTED", "RPC $method failed"))
            }
        }
    }

    internal fun handleNativeEvent(role: String, event: String, dataJson: String) {
        runCatching {
            when (event) {
                "session.state" -> {
                    val decoded = ProtocolJson.decodeFromString(SessionStateEvent.serializer(), dataJson)
                    // Go's session.Manager mirrors host session Connected/Closed/Failed events
                    // to the "ui" role for desktop multi-process IPC. Inside a single Android
                    // process, skip the duplicate "ui" mirror so consumers observe each transition once.
                    if (role == ROLE_UI && decoded.role == ROLE_HOST) {
                        return
                    }
                    val normalized = if (decoded.role.isEmpty()) decoded.copy(role = role) else decoded
                    // Audio is per controller session: drop leftovers and restore the default.
                    if (normalized.isTerminal) {
                        AudioPlayer.shared().apply {
                            clearQueue()
                            setMuted(false)
                        }
                    }
                    _sessionStates.tryEmit(normalized)
                    _events.tryEmit(NetEvent.SessionState(normalized))
                }
                "session.permission" -> {
                    val decoded = ProtocolJson.decodeFromString(SessionPermissionEvent.serializer(), dataJson)
                    _sessionPermissions.tryEmit(decoded)
                    _events.tryEmit(NetEvent.SessionPermission(decoded))
                }
                "session.incoming" -> {
                    // Go emits the full session.incoming payload to "host" and a subset to "ui"
                    // when approval is required. Only emit the authoritative "host" payload.
                    if (role == ROLE_UI) {
                        return
                    }
                    val decoded = ProtocolJson.decodeFromString(IncomingSessionEvent.serializer(), dataJson)
                    _incomingSessions.tryEmit(decoded)
                    _events.tryEmit(NetEvent.IncomingSession(decoded))
                }
                "session.approved" -> {
                    val decoded = ProtocolJson.decodeFromString(SessionApprovedEvent.serializer(), dataJson)
                    _sessionApproved.tryEmit(decoded)
                    _events.tryEmit(NetEvent.SessionApproved(decoded))
                }
                "session.stats" -> {
                    val decoded = ProtocolJson.decodeFromString(SessionStatsEvent.serializer(), dataJson)
                    _sessionStats.tryEmit(decoded)
                    _events.tryEmit(NetEvent.SessionStats(decoded))
                }
                "session.net_feedback" -> {
                    val decoded = ProtocolJson.decodeFromString(NetFeedbackEvent.serializer(), dataJson)
                    _netFeedback.tryEmit(decoded)
                    _events.tryEmit(NetEvent.NetFeedback(decoded))
                }
                "session.control" -> {
                    val decoded = ProtocolJson.decodeFromString(SessionControlEvent.serializer(), dataJson)
                    _sessionControls.tryEmit(decoded)
                    _events.tryEmit(NetEvent.SessionControl(decoded))
                }
                "pairing.updated" -> {
                    val decoded = ProtocolJson.decodeFromString(PairingInfo.serializer(), dataJson)
                    _pairingUpdates.tryEmit(decoded)
                    _events.tryEmit(NetEvent.PairingUpdated(decoded))
                }
                "device.status" -> {
                    val decoded = ProtocolJson.decodeFromString(DeviceStatusEvent.serializer(), dataJson)
                    _deviceStatus.value = decoded
                    _events.tryEmit(NetEvent.DeviceStatus(decoded))
                }
                "device.online" -> {
                    val decoded = ProtocolJson.decodeFromString(DeviceOnlineEvent.serializer(), dataJson)
                    _events.tryEmit(NetEvent.DeviceOnline(decoded))
                }
                "network.changed" -> {
                    _events.tryEmit(NetEvent.NetworkChanged)
                }
                "error" -> {
                    val decoded = ProtocolJson.decodeFromString(ProtocolError.serializer(), dataJson)
                    _events.tryEmit(NetEvent.Error(decoded))
                }
                else -> {
                    Log.d(TAG, "Ignoring unknown native event: $event")
                }
            }
        }.onFailure { err ->
            Log.w(TAG, "Failed to handle native event '$event' (role='$role'): ${err.message}")
        }
    }

    @Serializable
    private data class NativeStartConfig(
        @SerialName("data_dir")
        val dataDir: String,
        @SerialName("device_name")
        val deviceName: String,
        val platform: String,
        @SerialName("friendly_platform")
        val friendlyPlatform: String,
    )

    @Serializable
    private data class RpcEnvelope(
        val ok: Boolean = false,
        val result: JsonElement? = null,
        val error: ProtocolError? = null,
    )

    @Serializable
    private data class PairingJoinParams(
        val code: String,
        val password: String? = null,
    )

    @Serializable
    private data class ConnectResult(
        @SerialName("session_id")
        val sessionId: String,
    )

    @Serializable
    private data class SessionAcceptParams(
        @SerialName("session_id")
        val sessionId: String,
        val allow: SessionPermission,
    )

    @Serializable
    private data class SessionRejectParams(
        @SerialName("session_id")
        val sessionId: String,
        val reason: String,
    )

    @Serializable
    private data class SessionIdParams(
        @SerialName("session_id")
        val sessionId: String,
    )

    @Serializable
    private data class SessionControlParams(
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
        val off: Boolean? = null,
    )

    companion object {
        private const val TAG = "GoNetTransport"
        const val ROLE_UI = "ui"
        const val ROLE_HOST = "host"
    }
}
