package com.nyadesk.android.controller

import android.content.Context
import android.view.KeyEvent
import android.view.Surface
import com.nyadesk.android.core.ConnectRequest
import com.nyadesk.android.core.ControlAction
import com.nyadesk.android.core.ControllerSessionManager
import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.InputEvent
import com.nyadesk.android.core.NetTransport
import com.nyadesk.android.core.SessionIdCodec
import com.nyadesk.android.core.SessionPermission
import com.nyadesk.android.core.SessionStateEvent
import com.nyadesk.android.core.TouchInputMode
import com.nyadesk.android.core.VideoFrame
import com.nyadesk.android.domain.devices.isPairingCode
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

/**
 * Abstraction over [VideoDecoder] allowing pure-JVM unit tests of [DefaultControllerSessionManager]
 * without instantiating Android `MediaCodec`.
 */
internal interface VideoDecoderPort {
    val stats: StateFlow<VideoDecoderStats>
    fun setExpectedSessionId(sessionId: ULong?)
    fun attachSurface(surface: Surface)
    fun detachSurface()
    fun enqueueFrame(frame: VideoFrame)
    fun resetSession()
    fun release()
}

internal class MediaCodecVideoDecoderPort(
    onForceIdrNeeded: () -> Unit,
) : VideoDecoderPort {
    private val decoder = VideoDecoder(onForceIdrNeeded = onForceIdrNeeded)
    override val stats: StateFlow<VideoDecoderStats> = decoder.stats
    override fun setExpectedSessionId(sessionId: ULong?) = decoder.setExpectedSessionId(sessionId)
    override fun attachSurface(surface: Surface) = decoder.attachSurface(surface)
    override fun detachSurface() = decoder.detachSurface()
    override fun enqueueFrame(frame: VideoFrame) = decoder.enqueueFrame(frame)
    override fun resetSession() = decoder.resetSession()
    override fun release() = decoder.release()
}

/**
 * Production implementation of [ControllerSessionManager] wired by [com.nyadesk.android.core.AppContainer].
 *
 * Bridges [NetTransport] inbound video frames to low-latency [VideoDecoder], forwards controller
 * input events with full pressed-key/button release tracking, handles `force_idr` recovery,
 * and exposes reactive [ControllerSessionState] for Compose UI.
 */
class DefaultControllerSessionManager internal constructor(
    private val transport: NetTransport,
    private val scope: CoroutineScope,
    decoderFactory: (onForceIdrNeeded: () -> Unit) -> VideoDecoderPort,
) : ControllerSessionManager {

    /**
     * Standard constructor discovered reflectively by [com.nyadesk.android.core.AppContainer].
     */
    constructor(
        @Suppress("UNUSED_PARAMETER") context: Context,
        transport: NetTransport,
        scope: CoroutineScope,
    ) : this(
        transport = transport,
        scope = scope,
        decoderFactory = { onForceIdr -> MediaCodecVideoDecoderPort(onForceIdr) },
    )

    private val _state = MutableStateFlow(ControllerSessionState())
    override val state: StateFlow<ControllerSessionState> = _state.asStateFlow()

    private val keyboardMapper = KeyboardInputMapper()
    private val decoder: VideoDecoderPort = decoderFactory {
        scope.launch { requestForceIdr() }
    }

    private val collectorJobs = ArrayList<Job>(5)

    @Volatile
    private var activeSessionId: String? = null

    @Volatile
    private var surfaceAttached: Boolean = false

    @Volatile
    var currentScreen: Int = 0
        private set

    init {
        startEventCollectors()
    }

    override suspend fun connect(
        request: ConnectRequest,
        peerLabel: String,
    ): Result<String> {
        if (activeSessionId != null) {
            disconnect()
        }

        val label = peerLabel.ifBlank { request.deviceId }
        val requestedControl = request.mode == ConnectRequest.MODE_CONTROL
        val preservedTouchMode = _state.value.touchMode

        _state.value = ControllerSessionState(
            sessionId = null,
            peerDeviceId = request.deviceId,
            peerLabel = label,
            connectionState = SessionStateEvent.STATE_CONNECTING,
            permission = SessionPermission(view = true, control = requestedControl),
            touchMode = preservedTouchMode,
        )

        val result = transport.connect(request)
        result.onSuccess { sid ->
            activeSessionId = sid
            decoder.setExpectedSessionId(SessionIdCodec.parseU64(sid))
            _state.update { curr ->
                curr.copy(
                    sessionId = sid,
                    errorMessage = null,
                    recoverable = false,
                )
            }
        }.onFailure { err ->
            activeSessionId = null
            decoder.setExpectedSessionId(null)
            _state.update { curr ->
                curr.copy(
                    sessionId = null,
                    connectionState = SessionStateEvent.STATE_FAILED,
                    errorMessage = err.message ?: "Connection failed",
                    recoverable = true,
                )
            }
        }
        return result
    }

    override suspend fun connectByPairingCode(
        code: String,
        password: String?,
        mode: String,
    ): Result<String> {
        val trimmedCode = code.trim()
        if (!isPairingCode(trimmedCode)) {
            return Result.failure(IllegalArgumentException("Expected six ASCII letters or digits in the pairing code"))
        }

        if (activeSessionId != null) {
            disconnect()
        }

        val preservedTouchMode = _state.value.touchMode
        _state.value = ControllerSessionState(
            connectionState = SessionStateEvent.STATE_CONNECTING,
            touchMode = preservedTouchMode,
        )

        val lookup = transport.joinPairing(trimmedCode, password)
        val target = lookup.getOrElse { err ->
            _state.update { curr ->
                curr.copy(
                    connectionState = SessionStateEvent.STATE_FAILED,
                    errorMessage = err.message ?: "Pairing lookup failed",
                    recoverable = true,
                )
            }
            return Result.failure(err)
        }

        return connect(
            request = ConnectRequest(
                deviceId = target.deviceId,
                password = password,
                pairingCode = trimmedCode,
                mode = mode,
            ),
            peerLabel = target.deviceId,
        )
    }

    override suspend fun disconnect() {
        val sid = activeSessionId
        // Always release all held keys & mouse buttons before closing the session.
        releaseAllInputs()
        activeSessionId = null
        decoder.setExpectedSessionId(null)
        decoder.resetSession()

        val preservedTouchMode = _state.value.touchMode
        _state.value = ControllerSessionState(touchMode = preservedTouchMode)

        if (sid != null) {
            runCatching { transport.closeSession(sid) }
        }
    }

    override fun attachSurface(surface: Surface) {
        surfaceAttached = true
        decoder.attachSurface(surface)
        if (_state.value.isConnected) {
            scope.launch { requestForceIdr() }
        }
    }

    override fun detachSurface() {
        surfaceAttached = false
        decoder.detachSurface()
    }

    override fun setTouchMode(mode: TouchInputMode) {
        _state.update { it.copy(touchMode = mode) }
    }

    override fun sendInput(event: InputEvent) {
        val sid = activeSessionId ?: return
        val current = _state.value
        if (!current.permission.control) return
        if (current.connectionState == SessionStateEvent.STATE_CLOSED ||
            current.connectionState == SessionStateEvent.STATE_FAILED
        ) {
            return
        }
        keyboardMapper.recordOutgoingEvent(event)
        transport.sendInput(sid, event)
    }

    override fun sendText(text: String) {
        if (text.isEmpty()) return
        sendInput(InputEvent.KeyText(text))
    }

    override fun sendKeyCombo(hidCodes: List<Int>) {
        val sid = activeSessionId ?: return
        val current = _state.value
        if (!current.permission.control || !current.isActive) return
        keyboardMapper.emitKeyCombo(hidCodes) { ev ->
            transport.sendInput(sid, ev)
        }
    }

    override fun releaseAllInputs() {
        val sid = activeSessionId
        val releases = keyboardMapper.drainReleaseEvents()
        if (sid == null || releases.isEmpty()) return
        for (ev in releases) {
            transport.sendInput(sid, ev)
        }
    }

    /**
     * Convenience hook allowing Activities or Compose views to forward hardware [KeyEvent]s directly.
     */
    fun handleAndroidKeyEvent(event: KeyEvent): Boolean {
        if (!_state.value.permission.control || activeSessionId == null) return false
        return keyboardMapper.handleAndroidKeyEvent(event) { ev -> sendInput(ev) }
    }

    override suspend fun requestForceIdr() {
        val sid = activeSessionId ?: return
        runCatching { transport.sendControl(sid, ControlAction.forceIdr()) }
    }

    override suspend fun requestQuality(
        resolution: String?,
        codec: String?,
        fps: Int?,
        bitrateKbps: Int?,
    ) {
        val sid = activeSessionId ?: return
        val action = ControlAction(
            action = ControlAction.ACTION_SET_QUALITY,
            resolution = resolution,
            codec = codec,
            fps = fps,
            bitrateKbps = bitrateKbps,
        )
        runCatching { transport.sendControl(sid, action) }
    }

    override fun close() {
        releaseAllInputs()
        activeSessionId = null
        collectorJobs.forEach { it.cancel() }
        collectorJobs.clear()
        decoder.release()
    }

    private fun startEventCollectors() {
        collectorJobs += scope.launch {
            transport.sessionStates.collect { event ->
                val sid = activeSessionId ?: return@collect
                if (event.sessionId != sid) return@collect
                if (event.role.isNotEmpty() && event.role != SessionStateEvent.ROLE_UI) return@collect

                if (event.isTerminal) {
                    // Release all pressed keys/buttons before transitioning to terminal state.
                    releaseAllInputs()
                    decoder.resetSession()
                }

                _state.update { curr ->
                    val errMsg = event.error?.let { e ->
                        when {
                            e.message.isNotBlank() && e.code.isNotBlank() -> "${e.code}: ${e.message}"
                            e.message.isNotBlank() -> e.message
                            e.code.isNotBlank() -> e.code
                            else -> null
                        }
                    } ?: if (event.state == SessionStateEvent.STATE_CONNECTED) null else curr.errorMessage

                    curr.copy(
                        connectionState = event.state,
                        transport = event.transport.ifBlank { curr.transport },
                        remoteAddr = event.addr ?: curr.remoteAddr,
                        errorMessage = errMsg,
                        recoverable = event.recoverable,
                    )
                }

                if (event.state == SessionStateEvent.STATE_CONNECTED && surfaceAttached) {
                    requestForceIdr()
                }
            }
        }

        collectorJobs += scope.launch {
            transport.sessionPermissions.collect { event ->
                val sid = activeSessionId ?: return@collect
                if (event.sessionId != sid) return@collect

                val nextPerm = event.toPermission()
                if (!nextPerm.control) {
                    // Permission revoked: release any held remote keys/mouse buttons immediately.
                    releaseAllInputs()
                }
                if (!nextPerm.view) {
                    decoder.resetSession()
                }
                _state.update { curr -> curr.copy(permission = nextPerm) }
            }
        }

        collectorJobs += scope.launch {
            transport.sessionStats.collect { stats ->
                val sid = activeSessionId ?: return@collect
                if (stats.sessionId != sid) return@collect

                _state.update { curr ->
                    curr.copy(
                        rttMs = stats.rttMs,
                        remoteAddr = stats.addr ?: curr.remoteAddr,
                        transport = stats.transport ?: curr.transport,
                    )
                }
            }
        }

        collectorJobs += scope.launch {
            transport.inboundVideoFrames.collect { frame ->
                if (activeSessionId == null) return@collect
                decoder.enqueueFrame(frame)
            }
        }

        collectorJobs += scope.launch {
            decoder.stats.collect { decStats ->
                currentScreen = decStats.currentScreen
                _state.update { curr ->
                    curr.copy(
                        videoWidth = decStats.videoWidth,
                        videoHeight = decStats.videoHeight,
                        decodeFps = decStats.decodeFps,
                        codecName = decStats.codecName,
                    )
                }
            }
        }
    }
}

/**
 * Alias matching the architectural name in controller specs.
 */
typealias AndroidControllerEngine = DefaultControllerSessionManager
