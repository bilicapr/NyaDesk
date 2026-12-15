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
import com.nyadesk.android.net.FileTransferTransport
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.concurrent.atomic.AtomicLong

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
    private val appContext: Context? = null,
    clipboardSyncOverride: ClipboardSyncPort? = null,
) : ControllerSessionManager {

    /**
     * Standard constructor discovered reflectively by [com.nyadesk.android.core.AppContainer].
     */
    constructor(
        context: Context,
        transport: NetTransport,
        scope: CoroutineScope,
    ) : this(
        transport = transport,
        scope = scope,
        decoderFactory = { onForceIdr -> MediaCodecVideoDecoderPort(onForceIdr) },
        appContext = context,
    )

    private val _state = MutableStateFlow(ControllerSessionState())
    override val state: StateFlow<ControllerSessionState> = _state.asStateFlow()

    private val keyboardMapper = KeyboardInputMapper()
    private val decoder: VideoDecoderPort = decoderFactory {
        activeSessionId?.let { sid -> scope.launch { requestForceIdr(sid) } }
    }

    private val collectorJobs = ArrayList<Job>(6)
    private val sessionLock = Any()

    @Volatile
    private var activeSessionId: String? = null

    /**
     * Monotonic token of the current connect transaction. Every connect()/connectByPairingCode()
     * starts a new one; disconnect(), close() and a cancelled caller invalidate it. A handshake
     * result whose generation is no longer current is never adopted (F-12): the session the
     * engine created is closed instead of turning into a ghost session behind an idle UI.
     */
    private val connectGeneration = AtomicLong(0L)

    @Volatile
    private var surfaceSessionId: String? = null

    // Identity of the Surface currently handed to the decoder; used to reject stale
    // platform views that are disposed after a newer surface has been attached.
    @Volatile
    private var attachedSurface: Surface? = null

    @Volatile
    var currentScreen: Int = 0
        private set

    @Volatile
    private var clipboardSyncAnnounced = false

    /**
     * Created only when an Android context is available, keeping the JVM-only
     * constructor free of platform classes. The predicate reads live session state.
     */
    private val clipboardSync: ClipboardSyncPort? = clipboardSyncOverride ?: appContext?.let { ctx ->
        ClipboardSyncManager(
            context = ctx,
            isSyncAllowed = {
                val state = _state.value
                state.clipboardSyncEnabled && state.canControl
            },
            publish = ::publishClipboardText,
        )
    }

    /** Controller-side file sender; null when the transport lacks §2.6 support. */
    val fileTransfer: FileTransferManager? = appContext?.let { ctx ->
        (transport as? FileTransferTransport)?.let { FileTransferManager(ctx, it) }
    }

    init {
        clipboardSync?.setEnabled(_state.value.clipboardSyncEnabled)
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
        val preservedClipboardSync = _state.value.clipboardSyncEnabled
        clipboardSyncAnnounced = false

        _state.value = ControllerSessionState(
            sessionId = null,
            peerDeviceId = request.deviceId,
            peerLabel = label,
            connectionState = SessionStateEvent.STATE_CONNECTING,
            permission = SessionPermission(view = true, control = requestedControl),
            touchMode = preservedTouchMode,
            clipboardSyncEnabled = preservedClipboardSync,
        )

        val generation = connectGeneration.incrementAndGet()
        return awaitConnect(request, generation)
    }

    /**
     * Runs the native handshake for [generation]. The transport call is a blocking JNI RPC that
     * cannot be interrupted, so it runs to completion under [NonCancellable] and its outcome is
     * then either adopted or discarded. That way a cancellation (disconnect, foreground-service
     * stop, Activity teardown) always observes the session id the engine allocated and closes it,
     * and a late result can never overwrite a newer transaction or revive a cancelled one.
     */
    private suspend fun awaitConnect(request: ConnectRequest, generation: Long): Result<String> {
        val result = withContext(NonCancellable) {
            try {
                transport.connect(request)
            } catch (e: Exception) {
                Result.failure(e)
            }
        }
        if (!currentCoroutineContext().isActive) {
            result.getOrNull()?.let { sid -> runCatching { transport.closeSession(sid) } }
            cancelPendingConnect(generation)
            throw CancellationException("Connection cancelled")
        }
        result.onFailure { err ->
            synchronized(sessionLock) {
                if (connectGeneration.get() != generation) return@onFailure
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
        }
        val sid = result.getOrNull() ?: return result
        val adopted = synchronized(sessionLock) {
            if (connectGeneration.get() != generation) {
                false
            } else {
                activeSessionId = sid
                decoder.setExpectedSessionId(SessionIdCodec.parseU64(sid))
                _state.update { it.copy(sessionId = sid, errorMessage = null, recoverable = false) }
                true
            }
        }
        if (!adopted) {
            // The user cancelled or a newer connect superseded this handshake while the RPC was
            // in flight. The engine has created the session already, so close it there as well;
            // leaving it open is exactly the ghost session (no foreground service, no sid in UI).
            runCatching { transport.closeSession(sid) }
            return Result.failure(IllegalStateException("Connection cancelled"))
        }
        return result
    }

    /** Invalidates [generation] and returns to idle when the caller was cancelled mid-connect. */
    private fun cancelPendingConnect(generation: Long) {
        synchronized(sessionLock) {
            if (connectGeneration.get() != generation) return
            connectGeneration.incrementAndGet()
            if (activeSessionId != null) return
            decoder.setExpectedSessionId(null)
            decoder.resetSession()
            clipboardSyncAnnounced = false
            clipboardSync?.setSessionActive(false)
            fileTransfer?.onSessionEnded()
            _state.value = ControllerSessionState(
                touchMode = _state.value.touchMode,
                clipboardSyncEnabled = _state.value.clipboardSyncEnabled,
            )
        }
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
        val preservedClipboardSync = _state.value.clipboardSyncEnabled
        clipboardSyncAnnounced = false
        _state.value = ControllerSessionState(
            connectionState = SessionStateEvent.STATE_CONNECTING,
            touchMode = preservedTouchMode,
            clipboardSyncEnabled = preservedClipboardSync,
        )

        // The lookup belongs to the same cancellable transaction: a late pairing result must
        // not start a handshake after the user (or the foreground service) cancelled.
        val generation = connectGeneration.incrementAndGet()
        val lookup = withContext(NonCancellable) {
            try {
                transport.joinPairing(trimmedCode, password)
            } catch (e: Exception) {
                Result.failure(e)
            }
        }
        if (!currentCoroutineContext().isActive) {
            cancelPendingConnect(generation)
            throw CancellationException("Connection cancelled")
        }
        val target = lookup.getOrElse { err ->
            synchronized(sessionLock) {
                if (connectGeneration.get() == generation) {
                    _state.update { curr ->
                        curr.copy(
                            connectionState = SessionStateEvent.STATE_FAILED,
                            errorMessage = err.message ?: "Pairing lookup failed",
                            recoverable = true,
                        )
                    }
                }
            }
            return Result.failure(err)
        }

        val request = ConnectRequest(
            deviceId = target.deviceId,
            password = password,
            pairingCode = trimmedCode,
            mode = mode,
        )
        val started = synchronized(sessionLock) {
            if (connectGeneration.get() != generation) {
                false
            } else {
                _state.value = ControllerSessionState(
                    sessionId = null,
                    peerDeviceId = request.deviceId,
                    peerLabel = target.deviceId,
                    connectionState = SessionStateEvent.STATE_CONNECTING,
                    permission = SessionPermission(
                        view = true,
                        control = request.mode == ConnectRequest.MODE_CONTROL,
                    ),
                    touchMode = preservedTouchMode,
                    clipboardSyncEnabled = preservedClipboardSync,
                )
                true
            }
        }
        if (!started) return Result.failure(IllegalStateException("Connection cancelled"))
        return awaitConnect(request, generation)
    }

    override suspend fun disconnect() {
        val sid = synchronized(sessionLock) {
            // Invalidate any in-flight connect: its late result must not be adopted.
            connectGeneration.incrementAndGet()
            val sessionId = activeSessionId
            releaseAllInputs()
            activeSessionId = null
            detachSurfaceLocked(null)
            attachedSurface = null
            decoder.setExpectedSessionId(null)
            decoder.resetSession()
            clipboardSyncAnnounced = false
            clipboardSync?.setSessionActive(false)
            fileTransfer?.onSessionEnded()
            _state.value = ControllerSessionState(
                touchMode = _state.value.touchMode,
                clipboardSyncEnabled = _state.value.clipboardSyncEnabled,
            )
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
            attachedSurface = surface
            decoder.attachSurface(surface)
            sessionId
        }
        scope.launch { requestForceIdr(sid) }
        return true
    }

    override fun detachSurface(expectedSessionId: String?) {
        synchronized(sessionLock) { detachSurfaceLocked(expectedSessionId) }
    }

    override fun detachSurfaceIfCurrent(surface: Surface, expectedSessionId: String?) {
        synchronized(sessionLock) {
            if (attachedSurface !== surface) return
            detachSurfaceLocked(expectedSessionId)
        }
    }

    private fun detachSurfaceLocked(expectedSessionId: String?) {
        val sid = surfaceSessionId ?: return
        if (expectedSessionId != null && expectedSessionId != sid) return
        surfaceSessionId = null
        attachedSurface = null
        decoder.detachSurface()
        _state.update {
            if (it.sessionId == sid) it.copy(videoReady = false, decodeFps = 0f) else it
        }
    }

    override fun setTouchMode(mode: TouchInputMode, expectedSessionId: String?) {
        synchronized(sessionLock) {
            if (expectedSessionId != null && permittedSession(expectedSessionId, control = true) == null) return
            _state.update { it.copy(touchMode = mode) }
        }
    }

    override fun setClipboardSync(enabled: Boolean) {
        val changed = synchronized(sessionLock) {
            val previous = _state.value.clipboardSyncEnabled
            if (previous != enabled) {
                _state.update { it.copy(clipboardSyncEnabled = enabled) }
            }
            previous != enabled
        }
        if (!changed) return
        clipboardSync?.setEnabled(enabled)
        if (enabled) {
            startClipboardSyncIfAllowed(forceAnnounce = true)
        } else {
            clipboardSync?.setSessionActive(false)
            announceClipboardSync(false, force = true)
        }
    }

    /** Starts local listening and tells the host the switch state when control is held. */
    private fun startClipboardSyncIfAllowed(forceAnnounce: Boolean = false) {
        val state = _state.value
        if (!state.clipboardSyncEnabled || !state.canControl) return
        val sync = clipboardSync ?: return
        sync.setSessionActive(true)
        announceClipboardSync(true, force = forceAnnounce)
    }

    private fun stopClipboardSyncForSession() {
        clipboardSyncAnnounced = false
        clipboardSync?.setSessionActive(false)
    }

    private fun announceClipboardSync(enabled: Boolean, force: Boolean = false) {
        if (clipboardSync == null) return
        if (!force && clipboardSyncAnnounced == enabled) return
        val sid = synchronized(sessionLock) { permittedSession(null, control = true) } ?: return
        clipboardSyncAnnounced = enabled
        scope.launch { transport.sendControl(sid, ControlAction.clipboardSync(enabled)) }
    }

    /** Sends one local clipboard payload; returns false when the session lost control. */
    private fun publishClipboardText(text: String): Boolean {
        val sid = synchronized(sessionLock) { permittedSession(null, control = true) } ?: return false
        scope.launch { transport.sendControl(sid, ControlAction.clipboard(text)) }
        return true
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
        // A key-frame request is view-level (first frame after connect/rotate or
        // a stalled decoder); the peer meters repeats, so viewers may send it.
        val sid = permittedSession(expectedSessionId, control = false)
            ?: return Result.failure(SecurityException("View permission is required for force_idr"))
        return runCatching { transport.sendControl(sid, ControlAction.forceIdr()) }
            .getOrElse { Result.failure(it) }
    }

    override suspend fun requestMonitorPower(
        off: Boolean,
        expectedSessionId: String?,
    ): Result<Unit> {
        val sid = permittedSession(expectedSessionId, control = true)
            ?: return Result.failure(SecurityException("Control permission is required for monitor power"))
        return runCatching { transport.sendControl(sid, ControlAction.monitorPower(off)) }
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
            connectGeneration.incrementAndGet()
            releaseAllInputs()
            activeSessionId = null
        }
        collectorJobs.forEach { it.cancel() }
        collectorJobs.clear()
        clipboardSync?.close()
        fileTransfer?.close()
        decoder.release()
    }

    private fun startEventCollectors() {
        collectorJobs += scope.launch {
            transport.sessionStates.collect { event ->
                if (event.role.isNotEmpty() && event.role != SessionStateEvent.ROLE_UI) return@collect

                val errorText = event.error?.let {
                    listOf(it.code, it.message).filter(String::isNotBlank).joinToString(": ").ifEmpty { null }
                }
                val peerPlatform = event.peerPlatform.trim()
                synchronized(sessionLock) {
                    if (event.sessionId != activeSessionId) return@collect
                    _state.update { curr ->
                        curr.copy(
                            connectionState = event.state,
                            peerPlatform = if (event.isTerminal) "" else peerPlatform.ifEmpty { curr.peerPlatform },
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

                if (event.isTerminal) {
                    stopClipboardSyncForSession()
                    fileTransfer?.onSessionEnded()
                } else if (event.state == SessionStateEvent.STATE_CONNECTED) {
                    startClipboardSyncIfAllowed()
                }

                if (event.state == SessionStateEvent.STATE_CONNECTED && surfaceSessionId == event.sessionId) {
                    requestForceIdr(event.sessionId)
                }
            }
        }

        collectorJobs += scope.launch {
            transport.sessionPermissions.collect { event ->
                var grantedControl = false
                synchronized(sessionLock) {
                    if (event.sessionId != activeSessionId) return@collect
                    val nextPerm = event.toPermission()
                    _state.update { it.copy(permission = nextPerm, videoReady = it.videoReady && nextPerm.view) }
                    grantedControl = nextPerm.view && nextPerm.control
                    if (!nextPerm.view || !nextPerm.control) releaseAllInputs(event.sessionId)
                    if (!nextPerm.view) decoder.resetSession()
                }
                if (grantedControl) {
                    // Re-announce: the host ignores clipboard_sync sent without control.
                    startClipboardSyncIfAllowed(forceAnnounce = true)
                }
            }
        }

        // Remote clipboard events mirrored by the host (control permission is enforced host-side).
        collectorJobs += scope.launch {
            transport.sessionControls.collect { control ->
                synchronized(sessionLock) {
                    if (control.sessionId != activeSessionId) return@collect
                }
                when (control.action) {
                    ControlAction.ACTION_CLIPBOARD -> {
                        val text = control.text
                        val state = _state.value
                        if (!text.isNullOrEmpty() && state.clipboardSyncEnabled && state.canControl) {
                            clipboardSync?.onRemoteClipboard(text)
                        }
                    }
                    // Other host-bound actions will be consumed here as they gain ui-role meaning.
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
