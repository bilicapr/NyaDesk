package com.nyadesk.android.host

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.projection.MediaProjection
import android.os.SystemClock
import android.util.Log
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
            // F-32 (AND-HOST-04): control is only truly available while the accessibility
            // service is bound; a Settings entry alone cannot inject input.
            accessibilityEnabled = NyaDeskAccessibilityService.isConnected.value,
        ),
    )
    override val state: StateFlow<HostSessionState> = _state.asStateFlow()

    private var pendingOffer: IncomingSessionEvent? = null
    @Volatile
    private var activeSession: ActiveHostSessionRecord? = null
    private var activeEncoder: ScreenCaptureEncoder? = null
    private var encoderProjection: MediaProjection? = null
    private var abrController: AbrController? = null
    private var abrJob: Job? = null
    private var encoderRetryJob: Job? = null
    private var encoderRetryAttempt: Int = 0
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
        // F-32 (AND-HOST-04): `enabled` is a static Settings/UI hint (the Flutter bridge
        // derives it from getEnabledAccessibilityServiceList). It does not prove that the
        // service is bound, so it is only logged; availability always comes from the live
        // binding state below. Without a bound service input would be dropped by
        // InputInjector, so the effective permission must degrade to view-only immediately.
        Log.d(TAG, "Accessibility status hint=$enabled; using runtime binding state")
        scope.launch {
            mutex.withLock {
                val available = NyaDeskAccessibilityService.isConnected.value
                if (!available) inputInjector.releaseAll()
                _state.update { it.copy(accessibilityEnabled = available) }
                val session = activeSession ?: return@withLock
                session.accessibilityEnabled = available
                applyPermissionLocked(session)
            }
        }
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

            // The host's allow_control setting and accessibility availability are authoritative:
            // never trust the UI-supplied flag alone (A-N9 / A-N7).
            val cappedControl = allowControl &&
                pending.allowControl &&
                _state.value.accessibilityEnabled
            if (allowControl && !cappedControl) {
                Log.i(
                    TAG,
                    "Capping control for session=$sessionId " +
                        "(hostAllowControl=${pending.allowControl}, " +
                        "accessibility=${_state.value.accessibilityEnabled})",
                )
            }

            pendingOffer = null
            val record = buildSessionRecord(parsedId, pending, cappedControl)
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

        val allow = SessionPermission(view = true, control = offerToAccept.allowControlPolicy)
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
                // F-32: runtime binding only. The Settings list is a UI hint, never proof
                // that input injection can succeed.
                val available = connected
                if (!connected) {
                    inputInjector.releaseAll()
                }
                _state.update {
                    it.copy(accessibilityEnabled = available)
                }
                mutex.withLock {
                    val session = activeSession ?: return@withLock
                    session.accessibilityEnabled = available
                    applyPermissionLocked(session)
                }
            }
        }

        // Observe MediaProjection token availability from HostForegroundService.
        scope.launch {
            HostServiceBridge.mediaProjection.collect { projection ->
                // Keep the engine's host role in lockstep with the actual
                // projection token. The engine starts with host inactive, so
                // without this call every incoming offer is rejected as "host
                // unavailable"; a revoked token must also drop host sessions.
                transport.setRoleActive("host", projection != null)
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
                        // F-33 (AND-HOST-03): a re-authorization hands out a new
                        // MediaProjection token. The encoder is bound to the old token and
                        // has already been (or is about to be) stopped by its revocation
                        // callback, so retire it and let applyPermissionLocked rebuild.
                        if (activeEncoder != null && encoderProjection !== projection) {
                            stopEncoderAndAbrLocked()
                        }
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
                    // Accessibility availability gates control at accept time as well.
                    val effectiveControl = decision.allowControl && currentState.accessibilityEnabled
                    val record = buildSessionRecord(parsedId, offer, effectiveControl)
                    activeSession = record
                    autoAcceptControl = effectiveControl
                    _state.update {
                        it.copy(
                            currentFps = record.encoderConfig.clampedFps,
                            currentBitrateKbps = record.encoderConfig.bitrateKbps,
                        )
                    }
                    Log.i(TAG, "Auto-accepting incoming session=${offer.sessionId} control=$effectiveControl")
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
            val control = approved.allow.control && _state.value.accessibilityEnabled
            val record = buildSessionRecord(parsedId, pending, control).apply {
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
                    // View-level: viewers must be able to recover the first frame
                    // after connect/rotate. The controller's net meters repeats.
                    Log.d(TAG, "force_idr requested for session=${session.sessionId}")
                    activeEncoder?.requestKeyFrame()
                }
                ControlAction.ACTION_QUALITY, ControlAction.ACTION_SET_QUALITY -> {
                    if (!session.effectivePermission().control) {
                        Log.w(TAG, "Ignoring quality control from view-only session=${session.sessionId}")
                        return
                    }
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

        // F-33: a stopped encoder can never resume producing frames. Drop the stale
        // reference (and its ABR state) so the next line rebuilds capture.
        if (activeEncoder?.isRunning == false) {
            stopEncoderAndAbrLocked()
        }

        if (activeEncoder == null && encoderRetryJob?.isActive != true) {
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
        encoderRetryJob?.cancel()
        encoderRetryJob = null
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
            // F-33 (AND-HOST-05): clean up everything the failed start may have touched
            // (ABR controller, encoder, projection binding), then retry with backoff. If
            // the retries are exhausted the session is torn down and closed so the
            // controller is not left watching a black screen forever.
            runCatching { encoder.stop() }
            abrJob?.cancel()
            abrJob = null
            abrController = null
            encoderProjection = null
            if (activeEncoder === encoder) activeEncoder = null
            _state.update { it.copy(lastError = err) }
            scheduleEncoderRestartLocked(session, err)
            return
        }

        activeEncoder = encoder
        encoderProjection = projection
        encoderRetryAttempt = 0
        startAbrLoopLocked(session.sessionId, encoder, abr)
    }

    /** F-33: bounded retry for a failed encoder start; exhaustion tears the session down. */
    private fun scheduleEncoderRestartLocked(session: ActiveHostSessionRecord, lastError: String) {
        if (encoderRetryAttempt >= ENCODER_START_MAX_RETRIES) {
            Log.e(TAG, "Screen capture failed to start after retries: $lastError")
            teardownActiveSessionLocked()
            _state.update { it.copy(activeViewers = emptyList(), lastError = lastError) }
            HostForegroundService.updateViewerCount(appContext, 0)
            val failedSessionId = session.sessionId
            scope.launch { runCatching { transport.closeSession(failedSessionId) } }
            return
        }
        encoderRetryAttempt += 1
        val delayMs = ENCODER_START_RETRY_BASE_DELAY_MS * encoderRetryAttempt
        encoderRetryJob?.cancel()
        encoderRetryJob = scope.launch {
            delay(delayMs)
            mutex.withLock {
                if (activeSession?.sessionId != session.sessionId) return@withLock
                if (!session.ready() || !session.effectivePermission().view) return@withLock
                if (activeEncoder != null) return@withLock
                val projection = HostServiceBridge.mediaProjection.value ?: return@withLock
                Log.i(TAG, "Retrying capture start for session=${session.sessionId} attempt=$encoderRetryAttempt")
                startEncoderAndAbrLocked(session, projection)
            }
        }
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
        encoderRetryJob?.cancel()
        encoderRetryJob = null
        encoderRetryAttempt = 0
        abrJob?.cancel()
        abrJob = null
        abrController = null
        netFeedbackTracker.reset()
        activeEncoder?.stop()
        activeEncoder = null
        encoderProjection = null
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
        ).apply {
            accessibilityEnabled = _state.value.accessibilityEnabled
        }
    }

    companion object {
        private const val TAG = "DefaultHostSessionMgr"
        private const val ENCODER_START_MAX_RETRIES = 3
        private const val ENCODER_START_RETRY_BASE_DELAY_MS = 500L
    }
}
