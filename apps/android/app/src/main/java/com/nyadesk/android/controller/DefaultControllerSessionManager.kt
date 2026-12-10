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
        activeSessionId?.let { sid -> scope.launch { requestForceIdr(sid) } }
    }

    private val collectorJobs = ArrayList<Job>(5)
    private val sessionLock = Any()

    @Volatile
    private var activeSessionId: String? = null

    @Volatile
    private var surfaceSessionId: String? = null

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
            synchronized(sessionLock) {
                activeSessionId = sid
                decoder.setExpectedSessionId(SessionIdCodec.parseU64(sid))
                _state.update { it.copy(sessionId = sid, errorMessage = null, recoverable = false) }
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
        val sid = synchronized(sessionLock) {
            val sessionId = activeSessionId
            releaseAllInputs()
            activeSessionId = null
            detachSurface()
            decoder.setExpectedSessionId(null)
            decoder.resetSession()
            _state.value = ControllerSessionState(touchMode = _state.value.touchMode)
            sessionId
        }

        if (sid != null) {
            runCatching { transport.closeSession(sid) }
        }
    }

    override fun attachSurface(surface: Surface, expectedSessionId: String?): Boolean {
        val sid = synchronized(sessionLock) {
            val sessionId = permittedSession(expectedSessionId) ?: return false
            surfaceSessionId = sessionId
            decoder.attachSurface(surface)
            sessionId
        }
        scope.launch { requestForceIdr(sid) }
        return true
    }

    override fun detachSurface(expectedSessionId: String?) {
        synchronized(sessionLock) {
            val sid = surfaceSessionId ?: return
            if (expectedSessionId != null && expectedSessionId != sid) return
            surfaceSessionId = null
            decoder.detachSurface()
            _state.update {
                if (it.sessionId == sid) it.copy(videoReady = false, decodeFps = 0f) else it
            }
        }
    }

    override fun setTouchMode(mode: TouchInputMode, expectedSessionId: String?) {
        synchronized(sessionLock) {
            if (expectedSessionId != null && permittedSession(expectedSessionId, control = true) == null) return
            _state.update { it.copy(touchMode = mode) }
        }
    }

    override fun sendInput(event: InputEvent, expectedSessionId: String?) {
        synchronized(sessionLock) {
            val sid = permittedSession(expectedSessionId, control = true) ?: return
            keyboardMapper.recordOutgoingEvent(event)
            transport.sendInput(sid, event)
        }
    }

    override fun sendText(text: String, expectedSessionId: String?) {
        if (text.isEmpty()) return
        sendInput(InputEvent.KeyText(text), expectedSessionId)
    }

    override fun sendKeyCombo(hidCodes: List<Int>, expectedSessionId: String?) {
        synchronized(sessionLock) {
            val sid = permittedSession(expectedSessionId, control = true) ?: return
            keyboardMapper.emitKeyCombo(hidCodes) { ev ->
                transport.sendInput(sid, ev)
            }
        }
    }

    override fun releaseAllInputs(expectedSessionId: String?) {
        synchronized(sessionLock) {
            val sid = activeSessionId
            if (expectedSessionId != null && expectedSessionId != sid) return
            val releases = keyboardMapper.drainReleaseEvents()
            if (sid == null) return
            for (ev in releases) {
                transport.sendInput(sid, ev)
            }
        }
    }

    private fun permittedSession(expectedSessionId: String?, control: Boolean = false): String? {
        val state = _state.value
        val allowed = if (control) state.canControl else state.canView
        return state.sessionId?.takeIf { allowed && it == activeSessionId && (expectedSessionId == null || expectedSessionId == it) }
    }

    /**
     * Convenience hook allowing Activities or Compose views to forward hardware [KeyEvent]s directly.
     */
    fun handleAndroidKeyEvent(event: KeyEvent): Boolean {
        synchronized(sessionLock) {
            val sid = permittedSession(null, control = true) ?: return false
            return keyboardMapper.handleAndroidKeyEvent(event) { ev -> sendInput(ev, sid) }
        }
    }

    override suspend fun requestForceIdr(expectedSessionId: String?): Result<Unit> {
        // force_idr mutates host encoder state, so view-only sessions must not send it.
        val sid = permittedSession(expectedSessionId, control = true)
            ?: return Result.failure(SecurityException("Control permission is required for force_idr"))
        return runCatching { transport.sendControl(sid, ControlAction.forceIdr()) }
            .getOrElse { Result.failure(it) }
    }

    override suspend fun requestQuality(
        resolution: String?,
        codec: String?,
        fps: Int?,
        bitrateKbps: Int?,
        expectedSessionId: String?,
    ): Result<Unit> {
        // quality changes reconfigure the host encoder, so view-only sessions must not send them.
        val sid = permittedSession(expectedSessionId, control = true)
            ?: return Result.failure(SecurityException("Control permission is required for quality"))
        val action = ControlAction(
            action = ControlAction.ACTION_QUALITY,
            resolution = resolution,
            codec = codec,
            fps = fps,
            bitrateKbps = bitrateKbps,
        )
        return runCatching { transport.sendControl(sid, action) }
            .getOrElse { Result.failure(it) }
    }

    override fun close() {
        synchronized(sessionLock) {
            releaseAllInputs()
            activeSessionId = null
        }
        collectorJobs.forEach { it.cancel() }
        collectorJobs.clear()
        decoder.release()
    }

    private fun startEventCollectors() {
        collectorJobs += scope.launch {
            transport.sessionStates.collect { event ->
                if (event.role.isNotEmpty() && event.role != SessionStateEvent.ROLE_UI) return@collect

                val errorText = event.error?.let {
                    listOf(it.code, it.message).filter(String::isNotBlank).joinToString(": ").ifEmpty { null }
                }
                synchronized(sessionLock) {
                    if (event.sessionId != activeSessionId) return@collect
                    _state.update { curr ->
                        curr.copy(
                            connectionState = event.state,
                            transport = event.transport.ifBlank { curr.transport },
                            remoteAddr = event.addr ?: curr.remoteAddr,
                            errorMessage = errorText ?: curr.errorMessage.takeUnless {
                                event.state == SessionStateEvent.STATE_CONNECTED
                            },
                            recoverable = event.recoverable,
                            videoReady = curr.videoReady && !event.isTerminal,
                        )
                    }
                    if (event.isTerminal) {
                        releaseAllInputs(event.sessionId)
                        decoder.resetSession()
                    }
                }

                if (event.state == SessionStateEvent.STATE_CONNECTED && surfaceSessionId == event.sessionId) {
                    requestForceIdr(event.sessionId)
                }
            }
        }

        collectorJobs += scope.launch {
            transport.sessionPermissions.collect { event ->
                synchronized(sessionLock) {
                    if (event.sessionId != activeSessionId) return@collect
                    val nextPerm = event.toPermission()
                    _state.update { it.copy(permission = nextPerm, videoReady = it.videoReady && nextPerm.view) }
                    if (!nextPerm.view || !nextPerm.control) releaseAllInputs(event.sessionId)
                    if (!nextPerm.view) decoder.resetSession()
                }
            }
        }

        collectorJobs += scope.launch {
            transport.sessionStats.collect { stats ->
                _state.update { curr ->
                    if (curr.sessionId != stats.sessionId) return@update curr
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
                synchronized(sessionLock) {
                    if (activeSessionId != null && _state.value.canView) decoder.enqueueFrame(frame)
                }
            }
        }

        collectorJobs += scope.launch {
            decoder.stats.collect { decStats ->
                synchronized(sessionLock) {
                    val sid = surfaceSessionId ?: return@collect
                    if (sid != activeSessionId || decoder.stats.value != decStats) return@collect
                    currentScreen = decStats.currentScreen
                    _state.update { curr ->
                        if (!curr.canView) return@update curr
                        curr.copy(
                            videoWidth = decStats.videoWidth,
                            videoHeight = decStats.videoHeight,
                            decodeFps = decStats.decodeFps,
                            codecName = decStats.codecName,
                            videoReady = decStats.videoReady,
                        )
                    }
                }
            }
        }
    }
}

/**
 * Alias matching the architectural name in controller specs.
 */
typealias AndroidControllerEngine = DefaultControllerSessionManager
