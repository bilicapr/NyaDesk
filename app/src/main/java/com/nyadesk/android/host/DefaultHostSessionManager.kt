package com.nyadesk.android.host

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.projection.MediaProjection
import android.os.SystemClock
import android.util.Log
import com.nyadesk.android.core.ActiveHostViewer
import com.nyadesk.android.core.ControlAction
import com.nyadesk.android.core.HostSessionManager
import com.nyadesk.android.core.HostSessionState
import com.nyadesk.android.core.IncomingSessionEvent
import com.nyadesk.android.core.NetFeedbackEvent
import com.nyadesk.android.core.NetTransport
import com.nyadesk.android.core.SessionApprovedEvent
import com.nyadesk.android.core.SessionControlEvent
import com.nyadesk.android.core.SessionIdCodec
import com.nyadesk.android.core.SessionPermission
import com.nyadesk.android.core.SessionPermissionEvent
import com.nyadesk.android.core.SessionStateEvent
import com.nyadesk.android.core.SessionStatsEvent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

typealias AndroidHostEngine = DefaultHostSessionManager

/**
 * Pure session authorization & effective permission state machine matching
 * `NyaDesk/host/src/session.rs`.
 */
internal class ActiveHostSessionRecord(
    val sessionId: String,
    val sessionIdU64: ULong,
    val offer: IncomingSessionEvent,
    val allowControlPolicy: Boolean,
    var encoderConfig: HostEncoderConfig,
) {
    var accepted: Boolean = false
    var connected: Boolean = false
    var permission: SessionPermission? = null
    var transport: String = SessionStateEvent.TRANSPORT_QUIC
    var rttMs: Double = 0.0
    var relayQualityApplied: Boolean = false

    fun ready(): Boolean = accepted && connected

    fun effectivePermission(): SessionPermission {
        if (!ready()) return SessionPermission(view = false, control = false)
        val perm = permission
        val view = perm?.view ?: true
        val control = view && allowControlPolicy && (perm?.control == true)
        return SessionPermission(view = view, control = control)
    }

    /**
     * Caps initial capture quality once when connected over a relay link.
     * Never overrides subsequent explicit quality changes.
     */
    fun applyRelayInitialCapIfNeeded(): Boolean {
        if (relayQualityApplied) return false
        relayQualityApplied = true
        val cappedResolution = when (encoderConfig.resolutionPreset.lowercase()) {
            "540p" -> "540p"
            else -> AbrController.RELAY_INITIAL_RESOLUTION
        }
        encoderConfig = encoderConfig.copy(
            fps = minOf(encoderConfig.clampedFps, AbrController.RELAY_INITIAL_FPS),
            bitrateKbps = minOf(encoderConfig.bitrateKbps, AbrController.RELAY_INITIAL_BITRATE_KBPS),
            resolutionPreset = cappedResolution,
        )
        return true
    }

    fun toViewer(): ActiveHostViewer = ActiveHostViewer(
        sessionId = sessionId,
        peerDeviceId = offer.fromDeviceId,
        peerName = offer.fromName,
        peerPlatform = offer.fromPlatform,
        permission = effectivePermission(),
        transport = transport,
        rttMs = rttMs,
    )
}

internal sealed interface IncomingOfferDecision {
    data class Reject(val reason: String) : IncomingOfferDecision
    data object AwaitApproval : IncomingOfferDecision
    data class AutoAccept(val allowControl: Boolean) : IncomingOfferDecision
}

/**
 * Pure JVM-testable incoming host offer admission policy.
 */
internal object HostOfferPolicy {
    fun evaluate(
        offer: IncomingSessionEvent,
        hostEnabled: Boolean,
        projectionReady: Boolean,
        hasActiveOrPending: Boolean,
    ): IncomingOfferDecision = when {
        !hostEnabled || !projectionReady -> IncomingOfferDecision.Reject("Host screen sharing is not enabled")
        hasActiveOrPending -> IncomingOfferDecision.Reject("Host already has an active session")
        offer.fromDeviceId.isBlank() -> IncomingOfferDecision.Reject("Invalid peer identity")
        offer.fingerprint.isNotEmpty() && !isValidFingerprint(offer.fingerprint) ->
            IncomingOfferDecision.Reject("Invalid peer fingerprint")
        !offer.requiresApproval && !offer.autoAccept ->
            IncomingOfferDecision.Reject("Automatic acceptance is disabled")
        offer.requiresApproval -> IncomingOfferDecision.AwaitApproval
        else -> IncomingOfferDecision.AutoAccept(allowControl = offer.allowControl)
    }

    fun isValidFingerprint(fp: String): Boolean =
        fp.length == 64 && fp.all { ch -> ch in '0'..'9' || ch in 'a'..'f' || ch in 'A'..'F' }
}

/**
 * Production Android Host Engine implementing [HostSessionManager].
 *
 * Discovered and wired automatically by `AppContainer` via the 3-arg constructor
 * `(Context, NetTransport, CoroutineScope)`.
 */
class DefaultHostSessionManager(
    private val context: Context,
    private val transport: NetTransport,
    parentScope: CoroutineScope,
) : HostSessionManager {

    private val appContext = context.applicationContext
    private val scope = CoroutineScope(SupervisorJob(parentScope.coroutineContext[Job]) + Dispatchers.Default)
    private val mutex = Mutex()
    private val inputInjector = InputInjector(appContext)

    private val _state = MutableStateFlow(
        HostSessionState(
            accessibilityEnabled = NyaDeskAccessibilityService.isServiceEnabled(appContext),
        ),
    )
    override val state: StateFlow<HostSessionState> = _state.asStateFlow()

    private var pendingOffer: IncomingSessionEvent? = null
    @Volatile
    private var activeSession: ActiveHostSessionRecord? = null
    private var activeEncoder: ScreenCaptureEncoder? = null
    private var abrController: AbrController? = null
    private var abrJob: Job? = null
    private val netFeedbackTracker = NetFeedbackDeltaTracker()

    init {
        startObservers()
    }

    override fun onMediaProjectionResult(resultCode: Int, data: Intent) {
        if (resultCode != Activity.RESULT_OK) {
            _state.update {
                it.copy(
                    enabled = false,
                    mediaProjectionGranted = false,
                    lastError = "Screen capture permission was not granted",
                )
            }
            return
        }
        _state.update {
            it.copy(
                enabled = true,
                lastError = null,
            )
        }
        HostForegroundService.start(appContext, resultCode, data)
    }

    override fun disableHost() {
        scope.launch {
            val sessionToClose = mutex.withLock {
                val id = activeSession?.sessionId
                teardownActiveSessionLocked()
                pendingOffer = null
                _state.update {
                    it.copy(
                        enabled = false,
                        mediaProjectionGranted = false,
                        activeViewers = emptyList(),
                        pendingIncoming = null,
                    )
                }
                id
            }
            if (sessionToClose != null) {
                runCatching { transport.closeSession(sessionToClose) }
            }
            HostForegroundService.stop(appContext)
        }
    }

    override fun updateAccessibilityStatus(enabled: Boolean) {
        _state.update { it.copy(accessibilityEnabled = enabled || NyaDeskAccessibilityService.isConnected.value) }
    }

    override suspend fun approveIncoming(sessionId: String, allowControl: Boolean): Result<Unit> {
        val offerToAccept = mutex.withLock {
            val pending = pendingOffer
            if (pending == null || pending.sessionId != sessionId) {
                return Result.failure(IllegalStateException("No matching pending incoming session ($sessionId)"))
            }
            if (!_state.value.enabled || HostServiceBridge.mediaProjection.value == null) {
                pendingOffer = null
                _state.update { it.copy(pendingIncoming = null) }
                return Result.failure(IllegalStateException("Host screen sharing is not active"))
            }
            if (activeSession != null) {
                pendingOffer = null
                _state.update { it.copy(pendingIncoming = null) }
                return Result.failure(IllegalStateException("Another host session is already active"))
            }
            val parsedId = SessionIdCodec.parseU64(sessionId)
                ?: return Result.failure(IllegalArgumentException("Invalid session ID: $sessionId"))

            pendingOffer = null
            val record = buildSessionRecord(parsedId, pending, allowControl)
            activeSession = record
            _state.update {
                it.copy(
                    pendingIncoming = null,
                    currentFps = record.encoderConfig.clampedFps,
                    currentBitrateKbps = record.encoderConfig.bitrateKbps,
                )
            }
            record
        }

        val allow = SessionPermission(view = true, control = allowControl)
        val result = transport.acceptSession(sessionId, allow)
        mutex.withLock {
            val current = activeSession
            if (current != null && current.sessionId == offerToAccept.sessionId) {
                if (result.isSuccess) {
                    current.accepted = true
                    applyPermissionLocked(current)
                } else {
                    teardownActiveSessionLocked()
                    _state.update {
                        it.copy(
                            activeViewers = emptyList(),
                            lastError = result.exceptionOrNull()?.message,
                        )
                    }
                }
            }
        }
        return result
    }

    override suspend fun rejectIncoming(sessionId: String, reason: String): Result<Unit> {
        mutex.withLock {
            if (pendingOffer?.sessionId == sessionId) {
                pendingOffer = null
                _state.update { it.copy(pendingIncoming = null) }
            }
        }
        return transport.rejectSession(sessionId, reason)
    }

    override suspend fun kickSession(sessionId: String): Result<Unit> {
        mutex.withLock {
            if (activeSession?.sessionId == sessionId) {
                teardownActiveSessionLocked()
                _state.update { it.copy(activeViewers = emptyList()) }
                HostForegroundService.updateViewerCount(appContext, 0)
            }
        }
        return transport.closeSession(sessionId)
    }

    override fun close() {
        runCatching {
            activeSession = null
            pendingOffer = null
            activeEncoder?.stop()
            activeEncoder = null
            abrJob?.cancel()
            abrJob = null
            inputInjector.releaseAll()
        }
        HostForegroundService.stop(appContext)
        scope.cancel()
    }

    private fun startObservers() {
        // Observe AccessibilityService binding state live.
        scope.launch {
            NyaDeskAccessibilityService.isConnected.collect { connected ->
                if (!connected) {
                    inputInjector.releaseAll()
                }
                _state.update {
                    it.copy(
                        accessibilityEnabled = connected || NyaDeskAccessibilityService.isServiceEnabled(appContext),
                    )
                }
            }
        }

        // Observe MediaProjection token availability from HostForegroundService.
        scope.launch {
            HostServiceBridge.mediaProjection.collect { projection ->
                mutex.withLock {
                    val granted = projection != null
                    _state.update {
                        it.copy(
                            mediaProjectionGranted = granted,
                            enabled = if (granted) true else it.enabled,
                        )
                    }
                    val session = activeSession
                    if (projection != null && session != null) {
                        applyPermissionLocked(session)
                    }
                }
            }
        }

        // Handle user "Stop Sharing" notification click or Android 14+ MediaProjection revocation.
        scope.launch {
            HostServiceBridge.stopEvents.collect { reason ->
                Log.i(TAG, "HostForegroundService stopped: $reason")
                val sessionToClose = mutex.withLock {
                    val id = activeSession?.sessionId
                    teardownActiveSessionLocked()
                    pendingOffer = null
                    _state.update {
                        it.copy(
                            enabled = false,
                            mediaProjectionGranted = false,
                            activeViewers = emptyList(),
                            pendingIncoming = null,
                            lastError = if (reason.startsWith("Stopped by user")) null else reason,
                        )
                    }
                    id
                }
                if (sessionToClose != null) {
                    runCatching { transport.closeSession(sessionToClose) }
                }
            }
        }

        // Incoming session offers
        scope.launch {
            transport.incomingSessions.collect { offer ->
                handleIncomingOffer(offer)
            }
        }

        // Approval event emitted by net daemon (e.g., if approved externally)
        scope.launch {
            transport.sessionApproved.collect { approved ->
                handleSessionApproved(approved)
            }
        }

        // Session lifecycle state transitions
        scope.launch {
            transport.sessionStates.collect { event ->
                handleSessionState(event)
            }
        }

        // Session permission updates
        scope.launch {
            transport.sessionPermissions.collect { event ->
                handleSessionPermission(event)
            }
        }

        // Session RTT / transport telemetry
        scope.launch {
            transport.sessionStats.collect { stats ->
                handleSessionStats(stats)
            }
        }

        // Remote control commands (force_idr, quality/set_quality, lock_screen)
        scope.launch {
            transport.sessionControls.collect { control ->
                handleSessionControl(control)
            }
        }

        // Network congestion telemetry driving ABR
        scope.launch {
            transport.netFeedback.collect { fb ->
                handleNetFeedback(fb)
            }
        }

        // Remote input injection gated by active host session & permission.control
        scope.launch {
            transport.inboundInputEvents.collect { envelope ->
                val session = activeSession
                if (session != null &&
                    session.sessionId == envelope.sessionId &&
                    session.effectivePermission().control
                ) {
                    inputInjector.inject(envelope.event)
                }
            }
        }
    }

    private suspend fun handleIncomingOffer(offer: IncomingSessionEvent) {
        val parsedId = SessionIdCodec.parseU64(offer.sessionId)
        if (parsedId == null || parsedId == 0UL || parsedId.toString() != offer.sessionId) {
            Log.w(TAG, "Ignoring incoming offer with invalid session_id=${offer.sessionId}")
            return
        }

        var rejectReason: String? = null
        var autoAcceptControl: Boolean? = null

        mutex.withLock {
            if (activeSession?.sessionId == offer.sessionId || pendingOffer?.sessionId == offer.sessionId) {
                return
            }
            val currentState = _state.value
            val projectionReady = HostServiceBridge.mediaProjection.value != null
            when (
                val decision = HostOfferPolicy.evaluate(
                    offer = offer,
                    hostEnabled = currentState.enabled,
                    projectionReady = projectionReady,
                    hasActiveOrPending = activeSession != null || pendingOffer != null,
                )
            ) {
                is IncomingOfferDecision.Reject -> {
                    rejectReason = decision.reason
                }
                IncomingOfferDecision.AwaitApproval -> {
                    pendingOffer = offer
                    _state.update { it.copy(pendingIncoming = offer) }
                    Log.i(TAG, "Awaiting user approval for incoming session=${offer.sessionId} from=${offer.fromDeviceId}")
                }
                is IncomingOfferDecision.AutoAccept -> {
                    val record = buildSessionRecord(parsedId, offer, decision.allowControl)
                    activeSession = record
                    autoAcceptControl = decision.allowControl
                    _state.update {
                        it.copy(
                            currentFps = record.encoderConfig.clampedFps,
                            currentBitrateKbps = record.encoderConfig.bitrateKbps,
                        )
                    }
                    Log.i(TAG, "Auto-accepting incoming session=${offer.sessionId} control=${decision.allowControl}")
                }
            }
        }

        val reason = rejectReason
        if (reason != null) {
            Log.i(TAG, "Rejecting incoming session=${offer.sessionId}: $reason")
            runCatching { transport.rejectSession(offer.sessionId, reason) }
            return
        }

        val control = autoAcceptControl
        if (control != null) {
            val res = transport.acceptSession(
                offer.sessionId,
                SessionPermission(view = true, control = control),
            )
            mutex.withLock {
                val current = activeSession
                if (current != null && current.sessionId == offer.sessionId) {
                    if (res.isSuccess) {
                        current.accepted = true
                        applyPermissionLocked(current)
                    } else {
                        teardownActiveSessionLocked()
                        _state.update { it.copy(activeViewers = emptyList()) }
                    }
                }
            }
        }
    }

    private suspend fun handleSessionApproved(approved: SessionApprovedEvent) {
        val parsedId = SessionIdCodec.parseU64(approved.sessionId) ?: return
        mutex.withLock {
            val pending = pendingOffer
            if (pending == null || pending.sessionId != approved.sessionId) return
            pendingOffer = null
            _state.update { it.copy(pendingIncoming = null) }

            if (activeSession != null || !approved.allow.view) return
            val record = buildSessionRecord(parsedId, pending, approved.allow.control).apply {
                accepted = true
            }
            activeSession = record
            applyPermissionLocked(record)
        }
    }

    private suspend fun handleSessionState(event: SessionStateEvent) {
        if (event.role == SessionStateEvent.ROLE_UI) return

        mutex.withLock {
            if (event.isTerminal && pendingOffer?.sessionId == event.sessionId) {
                pendingOffer = null
                _state.update { it.copy(pendingIncoming = null) }
                return
            }

            val session = activeSession ?: return
            if (session.sessionId != event.sessionId) return

            if (event.transport.isNotBlank()) {
                session.transport = event.transport
            }

            when (event.state) {
                SessionStateEvent.STATE_CONNECTED -> {
                    session.connected = true
                    if (event.transport.equals(SessionStateEvent.TRANSPORT_RELAY, ignoreCase = true)) {
                        if (session.applyRelayInitialCapIfNeeded()) {
                            Log.i(
                                TAG,
                                "Relay transport detected for session=${session.sessionId}; " +
                                    "capping initial quality to ${session.encoderConfig}",
                            )
                            _state.update {
                                it.copy(
                                    currentFps = session.encoderConfig.clampedFps,
                                    currentBitrateKbps = session.encoderConfig.bitrateKbps,
                                )
                            }
                            activeEncoder?.updateConfig(session.encoderConfig)
                            abrController?.reset(
                                session.encoderConfig.clampedBitrateBps,
                                SystemClock.elapsedRealtime(),
                            )
                        }
                    }
                    applyPermissionLocked(session)
                }
                SessionStateEvent.STATE_CLOSED, SessionStateEvent.STATE_FAILED -> {
                    Log.i(TAG, "Host session=${session.sessionId} ended (${event.state})")
                    teardownActiveSessionLocked()
                    _state.update {
                        it.copy(
                            activeViewers = emptyList(),
                            lastError = event.error?.message?.takeIf { msg -> msg.isNotBlank() },
                        )
                    }
                    HostForegroundService.updateViewerCount(appContext, 0)
                }
                else -> Unit
            }
        }
    }

    private suspend fun handleSessionPermission(event: SessionPermissionEvent) {
        mutex.withLock {
            val session = activeSession ?: return
            if (session.sessionId != event.sessionId) return
            session.permission = event.toPermission()
            applyPermissionLocked(session)
        }
    }

    private suspend fun handleSessionStats(stats: SessionStatsEvent) {
        mutex.withLock {
            val session = activeSession ?: return
            if (session.sessionId != stats.sessionId) return
            session.rttMs = stats.rttMs
            if (!stats.transport.isNullOrBlank()) {
                session.transport = stats.transport
            }
            if (session.ready()) {
                _state.update { it.copy(activeViewers = listOf(session.toViewer())) }
            }
        }
    }

    private suspend fun handleSessionControl(control: SessionControlEvent) {
        mutex.withLock {
            val session = activeSession ?: return
            if (session.sessionId != control.sessionId) return

            when (control.action) {
                ControlAction.ACTION_FORCE_IDR -> {
                    Log.d(TAG, "force_idr requested for session=${session.sessionId}")
                    activeEncoder?.requestKeyFrame()
                }
                "quality", ControlAction.ACTION_SET_QUALITY -> {
                    val current = session.encoderConfig
                    val updated = current.copy(
                        fps = control.fps?.coerceIn(1, 240) ?: current.fps,
                        bitrateKbps = control.bitrateKbps?.coerceIn(200, 500_000) ?: current.bitrateKbps,
                        resolutionPreset = control.resolution ?: current.resolutionPreset,
                        codec = control.codec ?: current.codec,
                    )
                    session.encoderConfig = updated
                    abrController?.reset(updated.clampedBitrateBps, SystemClock.elapsedRealtime())
                    activeEncoder?.updateConfig(updated)
                    _state.update {
                        it.copy(
                            currentFps = updated.clampedFps,
                            currentBitrateKbps = updated.bitrateKbps,
                        )
                    }
                    Log.i(TAG, "Applied quality control for session=${session.sessionId}: $updated")
                }
                ControlAction.ACTION_LOCK_SCREEN -> {
                    if (session.effectivePermission().control) {
                        inputInjector.performLockScreen()
                    }
                }
                else -> Unit
            }
        }
    }

    private fun handleNetFeedback(event: NetFeedbackEvent) {
        val session = activeSession ?: return
        if (session.sessionId != event.sessionId) return
        netFeedbackTracker.onEvent(event)
    }

    private fun applyPermissionLocked(session: ActiveHostSessionRecord) {
        val effective = session.effectivePermission()
        if (!effective.control) {
            inputInjector.releaseAll()
        }

        if (session.ready()) {
            _state.update { it.copy(activeViewers = listOf(session.toViewer())) }
            HostForegroundService.updateViewerCount(appContext, 1)
        }

        if (!effective.view) {
            stopEncoderAndAbrLocked()
            return
        }

        if (activeEncoder == null) {
            val projection = HostServiceBridge.mediaProjection.value
            if (projection == null) {
                Log.w(TAG, "Cannot start capture for session=${session.sessionId}: MediaProjection unavailable")
                return
            }
            startEncoderAndAbrLocked(session, projection)
        }
    }

    private fun startEncoderAndAbrLocked(
        session: ActiveHostSessionRecord,
        projection: MediaProjection,
    ) {
        netFeedbackTracker.reset()
        val nowMs = SystemClock.elapsedRealtime()
        val abr = AbrController(
            initialMaxBitrateBps = session.encoderConfig.clampedBitrateBps,
            nowMs = nowMs,
        )
        abrController = abr

        val encoder = ScreenCaptureEncoder(
            context = appContext,
            sessionId = session.sessionIdU64,
            mediaProjection = projection,
            initialConfig = session.encoderConfig,
            sendRawPacket = { rawPacket -> transport.sendVideoFrameRaw(rawPacket) },
            onDimensionsChanged = { w, h -> inputInjector.updateDisplaySize(w, h) },
            onFatalError = { errMsg ->
                scope.launch {
                    val failedId = mutex.withLock {
                        if (activeSession?.sessionId != session.sessionId) return@withLock null
                        teardownActiveSessionLocked()
                        _state.update {
                            it.copy(
                                activeViewers = emptyList(),
                                lastError = errMsg,
                            )
                        }
                        HostForegroundService.updateViewerCount(appContext, 0)
                        session.sessionId
                    }
                    if (failedId != null) {
                        runCatching { transport.closeSession(failedId) }
                    }
                }
            },
        )

        val started = encoder.start()
        if (started.isFailure) {
            val err = started.exceptionOrNull()?.message ?: "Screen capture startup failed"
            _state.update { it.copy(lastError = err) }
            return
        }

        activeEncoder = encoder
        startAbrLoopLocked(session.sessionId, encoder, abr)
    }

    private fun startAbrLoopLocked(
        sessionId: String,
        encoder: ScreenCaptureEncoder,
        abr: AbrController,
    ) {
        abrJob?.cancel()
        abrJob = scope.launch {
            var lastTickMs = SystemClock.elapsedRealtime()
            while (isActive) {
                delay(1_000L)
                val nowMs = SystemClock.elapsedRealtime()
                val elapsedSec = ((nowMs - lastTickMs).coerceAtLeast(1L)) / 1000.0
                lastTickMs = nowMs

                val stats = encoder.takeStatsSnapshot()
                val netSample = netFeedbackTracker.takeSample()
                val txKbps = (stats.txBytes.toDouble() * 8.0 / 1000.0) / elapsedSec

                val nextBps = abr.evaluate(
                    nowMs = nowMs,
                    localDrops = stats.droppedFrames,
                    txKbps = txKbps,
                    encOk = stats.encodedFrames,
                    net = netSample,
                )

                if (nextBps != null) {
                    Log.i(
                        TAG,
                        "ABR adjusted session=$sessionId bitrate=${nextBps / 1000}kbps " +
                            "(max=${abr.userMaxBitrateBps / 1000}kbps, tx=${txKbps.toInt()}kbps, " +
                            "rtt=${netSample.rttMs}ms, q=${netSample.videoQueueLen}, congested=${netSample.congested})",
                    )
                    encoder.updateBitrate(nextBps)
                    _state.update { it.copy(currentBitrateKbps = (nextBps / 1000).coerceAtLeast(1)) }
                }
            }
        }
    }

    private fun stopEncoderAndAbrLocked() {
        abrJob?.cancel()
        abrJob = null
        abrController = null
        netFeedbackTracker.reset()
        activeEncoder?.stop()
        activeEncoder = null
    }

    private fun teardownActiveSessionLocked() {
        activeSession = null
        inputInjector.releaseAll()
        stopEncoderAndAbrLocked()
    }

    private fun buildSessionRecord(
        sessionIdU64: ULong,
        offer: IncomingSessionEvent,
        allowControl: Boolean,
    ): ActiveHostSessionRecord {
        val config = HostEncoderConfig(
            codec = offer.codec.ifBlank { "h264" },
            resolutionPreset = offer.resolution.ifBlank { "auto" },
            fps = offer.fps.coerceIn(1, 240),
            bitrateKbps = offer.bitrateKbps.coerceIn(200, 500_000),
            screen = 0,
        )
        return ActiveHostSessionRecord(
            sessionId = offer.sessionId,
            sessionIdU64 = sessionIdU64,
            offer = offer,
            allowControlPolicy = allowControl,
            encoderConfig = config,
        )
    }

    companion object {
        private const val TAG = "DefaultHostSessionMgr"
    }
}
