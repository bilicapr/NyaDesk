package com.nyadesk.android.controller

import android.graphics.SurfaceTexture
import android.view.Surface
import com.nyadesk.android.core.ConnectRequest
import com.nyadesk.android.core.ControlAction
import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.DeviceInfo
import com.nyadesk.android.core.DeviceStatusEvent
import com.nyadesk.android.core.HidKeyMap
import com.nyadesk.android.core.IncomingSessionEvent
import com.nyadesk.android.core.InputEnvelope
import com.nyadesk.android.core.InputEvent
import com.nyadesk.android.core.NetEvent
import com.nyadesk.android.core.NetFeedbackEvent
import com.nyadesk.android.core.NetTransport
import com.nyadesk.android.core.PairingInfo
import com.nyadesk.android.core.PairingLookupResult
import com.nyadesk.android.core.SessionApprovedEvent
import com.nyadesk.android.core.SessionControlEvent
import com.nyadesk.android.core.SessionPermission
import com.nyadesk.android.core.SessionPermissionEvent
import com.nyadesk.android.core.SessionStateEvent
import com.nyadesk.android.core.SessionStatsEvent
import com.nyadesk.android.core.SettingsUpdate
import com.nyadesk.android.core.VideoFrame
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class DefaultControllerSessionManagerTest {

    private class FakeNetTransport : NetTransport {
        override val isRunning = MutableStateFlow(true)
        override val deviceStatus = MutableStateFlow(DeviceStatusEvent(online = true))

        private val _events = MutableSharedFlow<NetEvent>(extraBufferCapacity = 32)
        override val events = _events.asSharedFlow()

        val sessionStatesFlow = MutableSharedFlow<SessionStateEvent>(extraBufferCapacity = 16)
        override val sessionStates = sessionStatesFlow.asSharedFlow()

        val sessionPermissionsFlow = MutableSharedFlow<SessionPermissionEvent>(extraBufferCapacity = 16)
        override val sessionPermissions = sessionPermissionsFlow.asSharedFlow()

        override val incomingSessions = MutableSharedFlow<IncomingSessionEvent>(extraBufferCapacity = 8)
        override val sessionApproved = MutableSharedFlow<SessionApprovedEvent>(extraBufferCapacity = 8)

        val sessionStatsFlow = MutableSharedFlow<SessionStatsEvent>(extraBufferCapacity = 16)
        override val sessionStats = sessionStatsFlow.asSharedFlow()

        override val netFeedback = MutableSharedFlow<NetFeedbackEvent>(extraBufferCapacity = 8)
        override val sessionControls = MutableSharedFlow<SessionControlEvent>(extraBufferCapacity = 8)
        override val pairingUpdates = MutableSharedFlow<PairingInfo>(extraBufferCapacity = 8)

        val inboundVideoFramesFlow = MutableSharedFlow<VideoFrame>(extraBufferCapacity = 16)
        override val inboundVideoFrames = inboundVideoFramesFlow.asSharedFlow()

        override val inboundInputEvents = MutableSharedFlow<InputEnvelope>(extraBufferCapacity = 8)

        val sentInputs = mutableListOf<Pair<String, InputEvent>>()
        val sentControls = mutableListOf<Pair<String, ControlAction>>()
        val closedSessions = mutableListOf<String>()
        val lookedUpCodes = mutableListOf<String>()
        val connectRequests = mutableListOf<ConnectRequest>()
        var nextSessionId = "123456789"
        var pairingLookupDevice = "ABC234567"

        /** Scripted outcomes for connect() calls, consumed in order (default: immediate success). */
        class ConnectStep(
            val gate: CompletableDeferred<Unit>? = null,
            val failure: Throwable? = null,
            val sessionId: String? = null,
        )

        val connectScript = ArrayDeque<ConnectStep>()
        var nextJoinGate: CompletableDeferred<Unit>? = null

        override suspend fun start(dataDir: String, deviceName: String): Result<DeviceInfo> =
            Result.success(DeviceInfo(deviceId = "LOCAL1234"))

        override suspend fun stop() {}
        override fun notifyNetworkChanged() {}
        override suspend fun deviceInfo(): Result<DeviceInfo> = Result.success(DeviceInfo())
        override suspend fun createPairing(): Result<PairingInfo> = Result.success(PairingInfo("123456", 0L))
        override suspend fun joinPairing(code: String, password: String?): Result<PairingLookupResult> {
            lookedUpCodes += code
            val gate = nextJoinGate
            nextJoinGate = null
            gate?.await()
            return Result.success(PairingLookupResult(deviceId = pairingLookupDevice, fingerprint = "fp"))
        }

        override suspend fun connect(request: ConnectRequest): Result<String> {
            connectRequests += request
            val step = connectScript.removeFirstOrNull()
            step?.gate?.await()
            if (step?.failure != null) return Result.failure(step.failure)
            if (step?.sessionId != null) return Result.success(step.sessionId)
            return Result.success(nextSessionId)
        }
        override suspend fun acceptSession(sessionId: String, allow: SessionPermission): Result<Unit> = Result.success(Unit)
        override suspend fun rejectSession(sessionId: String, reason: String): Result<Unit> = Result.success(Unit)
        override suspend fun closeSession(sessionId: String): Result<Unit> {
            closedSessions.add(sessionId)
            return Result.success(Unit)
        }

        override suspend fun sendControl(sessionId: String, action: ControlAction): Result<Unit> {
            sentControls.add(sessionId to action)
            return Result.success(Unit)
        }

        override suspend fun updateSettings(update: SettingsUpdate): Result<Unit> = Result.success(Unit)
        override fun sendInput(sessionId: String, event: InputEvent): Boolean {
            sentInputs.add(sessionId to event)
            return true
        }

        override fun sendVideoFrameRaw(rawPacket: ByteArray): Boolean = true
        override fun setRoleActive(role: String, active: Boolean) {}
    }

    private class FakeDecoderPort(
        val onForceIdr: () -> Unit,
    ) : VideoDecoderPort {
        val mutableStats = MutableStateFlow(VideoDecoderStats())
        override val stats: StateFlow<VideoDecoderStats> = mutableStats.asStateFlow()
        var lastExpectedSessionId: ULong? = null
        val enqueuedFrames = mutableListOf<VideoFrame>()
        var resetCount = 0
        var detachCount = 0
        var released = false

        override fun setExpectedSessionId(sessionId: ULong?) {
            lastExpectedSessionId = sessionId
        }

        override fun attachSurface(surface: Surface) {}
        override fun detachSurface() {
            detachCount++
            mutableStats.value = VideoDecoderStats()
        }
        override fun enqueueFrame(frame: VideoFrame) {
            enqueuedFrames.add(frame)
        }

        override fun resetSession() {
            resetCount++
            mutableStats.value = VideoDecoderStats()
        }

        override fun release() {
            released = true
        }
    }

    @Test
    fun mixedCasePairingCodeReachesLookupAndSessionUnchanged() = runTest {
        val transport = FakeNetTransport()
        val manager = DefaultControllerSessionManager(
            transport = transport,
            scope = TestScope(StandardTestDispatcher(testScheduler)),
            decoderFactory = ::FakeDecoderPort,
        )
        try {
            assertTrue(manager.connectByPairingCode("Ａb1234").isFailure)
            assertTrue(transport.lookedUpCodes.isEmpty())
            assertTrue(manager.connectByPairingCode("aB1234", mode = ConnectRequest.MODE_VIEW).isSuccess)
            assertEquals(listOf("aB1234"), transport.lookedUpCodes)
            assertEquals(
                ConnectRequest(deviceId = transport.pairingLookupDevice, pairingCode = "aB1234", mode = ConnectRequest.MODE_VIEW),
                transport.connectRequests.single(),
            )
            assertEquals(transport.pairingLookupDevice, manager.state.value.peerDeviceId)
        } finally {
            manager.close()
        }
    }

    @Test
    fun peerPlatformFollowsSessionStateAndClearsOnSwitchAndEnd() = runTest {
        val transport = FakeNetTransport()
        val managerScope = TestScope(StandardTestDispatcher(testScheduler))
        val manager = DefaultControllerSessionManager(
            transport = transport,
            scope = managerScope,
            decoderFactory = ::FakeDecoderPort,
        )
        try {
            managerScope.advanceUntilIdle()
            assertTrue(manager.connect(ConnectRequest(deviceId = "PEER1", mode = ConnectRequest.MODE_CONTROL)).isSuccess)

            transport.sessionStatesFlow.emit(
                SessionStateEvent(
                    sessionId = "123456789",
                    role = SessionStateEvent.ROLE_UI,
                    state = SessionStateEvent.STATE_CONNECTED,
                    peerPlatform = "Android",
                ),
            )
            managerScope.advanceUntilIdle()
            assertEquals("Android", manager.state.value.peerPlatform)

            // Older peers omit peer_platform; the known value must survive.
            transport.sessionStatesFlow.emit(
                SessionStateEvent(
                    sessionId = "123456789",
                    role = SessionStateEvent.ROLE_UI,
                    state = SessionStateEvent.STATE_CONNECTED,
                ),
            )
            managerScope.advanceUntilIdle()
            assertEquals("Android", manager.state.value.peerPlatform)

            // Switching sessions resets the platform until the new peer reports it.
            assertTrue(manager.connect(ConnectRequest(deviceId = "PEER2", mode = ConnectRequest.MODE_CONTROL)).isSuccess)
            managerScope.advanceUntilIdle()
            assertEquals("", manager.state.value.peerPlatform)

            transport.sessionStatesFlow.emit(
                SessionStateEvent(
                    sessionId = "123456789",
                    role = SessionStateEvent.ROLE_UI,
                    state = SessionStateEvent.STATE_CONNECTED,
                    peerPlatform = "Windows",
                ),
            )
            managerScope.advanceUntilIdle()
            assertEquals("Windows", manager.state.value.peerPlatform)

            transport.sessionStatesFlow.emit(
                SessionStateEvent(
                    sessionId = "123456789",
                    role = SessionStateEvent.ROLE_UI,
                    state = SessionStateEvent.STATE_CLOSED,
                ),
            )
            managerScope.advanceUntilIdle()
            assertEquals("", manager.state.value.peerPlatform)
        } finally {
            manager.close()
        }
    }

    @Test
    fun connectRoutesFramesTracksStatsAndReleasesHeldInputsOnPermissionRevokeAndDisconnect() = runTest {
        val transport = FakeNetTransport()
        val managerScope = TestScope(StandardTestDispatcher(testScheduler))
        lateinit var fakeDecoder: FakeDecoderPort
        val manager = DefaultControllerSessionManager(
            transport = transport,
            scope = managerScope,
            decoderFactory = { onIdr ->
                FakeDecoderPort(onIdr).also { fakeDecoder = it }
            },
        )
        // Let the manager's event collectors subscribe before emitting on replay-less SharedFlows.
        managerScope.advanceUntilIdle()

        val res = manager.connectByPairingCode("654321", mode = ConnectRequest.MODE_CONTROL)
        assertTrue(res.isSuccess)
        assertEquals("123456789", res.getOrNull())
        assertEquals(123456789uL, fakeDecoder.lastExpectedSessionId)

        transport.sessionStatesFlow.emit(
            SessionStateEvent(
                sessionId = "123456789",
                role = SessionStateEvent.ROLE_UI,
                state = SessionStateEvent.STATE_CONNECTED,
                transport = SessionStateEvent.TRANSPORT_QUIC,
                addr = "1.2.3.4:4433",
            ),
        )
        transport.sessionStatsFlow.emit(
            SessionStatsEvent(sessionId = "123456789", rttMs = 18.5),
        )
        managerScope.advanceUntilIdle()
        val firstSurface = Surface(SurfaceTexture(0))
        manager.attachSurface(firstSurface, expectedSessionId = "123456789")

        fakeDecoder.mutableStats.value = VideoDecoderStats(
            videoWidth = 1920,
            videoHeight = 1080,
            codecName = "H.265",
            currentScreen = 1,
        )
        managerScope.advanceUntilIdle()
        assertFalse(manager.state.value.videoReady)

        fakeDecoder.mutableStats.value = fakeDecoder.mutableStats.value.copy(videoReady = true)
        managerScope.advanceUntilIdle()

        val st = manager.state.value
        assertTrue(st.isConnected)
        assertTrue(st.videoReady)
        assertEquals(0f, st.decodeFps, 0f)
        assertEquals(18.5, st.rttMs, 0.01)
        assertEquals(1920, st.videoWidth)
        assertEquals(1080, st.videoHeight)
        assertEquals("H.265", st.codecName)
        assertEquals(1, manager.currentScreen)

        // Inbound video frame is forwarded to decoder
        val frame = VideoFrame(
            sessionId = 123456789uL,
            seq = 1uL,
            flags = VideoFrame.buildFlags(keyframe = true, codecId = VideoFrame.CODEC_HEVC),
            screen = 1,
            width = 1920,
            height = 1080,
            ptsUs = 1000uL,
            nal = byteArrayOf(0, 0, 0, 1, 0x26, 0x01),
        )
        transport.inboundVideoFramesFlow.emit(frame)
        managerScope.advanceUntilIdle()
        assertEquals(1, fakeDecoder.enqueuedFrames.size)

        // Decoder force_idr callback sends protocol force_idr control action
        fakeDecoder.onForceIdr()
        managerScope.advanceUntilIdle()
        assertEquals(ControlAction.ACTION_FORCE_IDR, transport.sentControls.last().second.action)

        manager.sendText("old session", expectedSessionId = "999999999")
        manager.sendKeyCombo(listOf(HidKeyMap.HID_A), expectedSessionId = "999999999")
        assertTrue(transport.sentInputs.isEmpty())

        // Hold down a key and left mouse button, then revoke control permission -> must auto-release!
        manager.sendInput(InputEvent.Key(HidKeyMap.HID_LEFT_SHIFT, down = true))
        manager.sendInput(InputEvent.MouseButton(InputEvent.BUTTON_LEFT, down = true))
        transport.sentInputs.clear()

        transport.sessionPermissionsFlow.emit(
            SessionPermissionEvent(sessionId = "123456789", view = true, control = false),
        )
        managerScope.advanceUntilIdle()

        assertFalse(manager.state.value.permission.control)
        assertEquals(
            listOf(
                "123456789" to InputEvent.MouseButton(InputEvent.BUTTON_LEFT, down = false),
                "123456789" to InputEvent.Key(HidKeyMap.HID_LEFT_SHIFT, down = false),
            ),
            transport.sentInputs,
        )

        // Further inputs are blocked while permission.control == false
        transport.sentInputs.clear()
        manager.sendInput(InputEvent.Key(HidKeyMap.HID_A, down = true))
        assertTrue(transport.sentInputs.isEmpty())

        // A stale platform view (disposed after Activity/engine recreation) must not
        // detach the surface that a newer view has already attached.
        val staleSurface = Surface(SurfaceTexture(1))
        manager.detachSurfaceIfCurrent(staleSurface, expectedSessionId = "123456789")
        managerScope.advanceUntilIdle()
        assertTrue(manager.state.value.videoReady)
        assertEquals(0, fakeDecoder.detachCount)

        manager.detachSurface(expectedSessionId = "999999999")
        assertTrue(manager.state.value.videoReady)
        manager.detachSurfaceIfCurrent(firstSurface, expectedSessionId = "123456789")
        managerScope.advanceUntilIdle()
        assertFalse(manager.state.value.videoReady)
        assertEquals(1, fakeDecoder.detachCount)

        // Disconnect closes session and resets state
        manager.disconnect()
        assertEquals(listOf("123456789"), transport.closedSessions)
        assertNull(manager.state.value.sessionId)
        assertEquals(ControllerSessionState.STATE_IDLE, manager.state.value.connectionState)

        manager.close()
        assertTrue(fakeDecoder.released)
    }

    @Test
    fun monitorPowerRequiresControlAndForwardsOffFlag() = runTest {
        val transport = FakeNetTransport()
        val managerScope = TestScope(StandardTestDispatcher(testScheduler))
        val manager = DefaultControllerSessionManager(
            transport = transport,
            scope = managerScope,
            decoderFactory = { onIdr -> FakeDecoderPort(onIdr) },
        )
        managerScope.advanceUntilIdle()

        assertTrue(manager.connect(ConnectRequest(deviceId = "PEER12345", mode = ConnectRequest.MODE_CONTROL)).isSuccess)
        transport.sessionStatesFlow.emit(
            SessionStateEvent(
                sessionId = "123456789",
                role = SessionStateEvent.ROLE_UI,
                state = SessionStateEvent.STATE_CONNECTED,
            ),
        )
        managerScope.advanceUntilIdle()

        assertTrue(manager.requestMonitorPower(true, "123456789").isSuccess)
        assertEquals(ControlAction.ACTION_MONITOR_POWER, transport.sentControls.last().second.action)
        assertEquals(true, transport.sentControls.last().second.off)
        assertTrue(manager.requestMonitorPower(false).isSuccess)
        assertEquals(false, transport.sentControls.last().second.off)

        // A stale session ID must not reach the transport.
        val sentBefore = transport.sentControls.size
        assertTrue(manager.requestMonitorPower(true, "999999999").isFailure)
        assertEquals(sentBefore, transport.sentControls.size)

        transport.sessionPermissionsFlow.emit(
            SessionPermissionEvent(sessionId = "123456789", view = true, control = false),
        )
        managerScope.advanceUntilIdle()
        assertTrue(manager.requestMonitorPower(false).isFailure)
        assertEquals(sentBefore, transport.sentControls.size)

        manager.close()
    }

    @Test
    fun releasesHeldKeysAndButtonsOnDisconnectAndTerminalSessionState() = runTest {
        val transport = FakeNetTransport()
        val managerScope = TestScope(StandardTestDispatcher(testScheduler))
        val manager = DefaultControllerSessionManager(
            transport = transport,
            scope = managerScope,
            decoderFactory = { onIdr -> FakeDecoderPort(onIdr) },
        )
        managerScope.advanceUntilIdle()

        val res = manager.connect(ConnectRequest(deviceId = "PEER12345", mode = ConnectRequest.MODE_CONTROL))
        assertTrue(res.isSuccess)
        manager.sendInput(InputEvent.Key(HidKeyMap.HID_A, down = true))
        assertTrue(transport.sentInputs.isEmpty())
        transport.sessionStatesFlow.emit(
            SessionStateEvent(
                sessionId = "123456789",
                role = SessionStateEvent.ROLE_UI,
                state = SessionStateEvent.STATE_CONNECTED,
            ),
        )
        managerScope.advanceUntilIdle()

        // Hold Ctrl + A + Left Mouse, then disconnect -> all must be released before closeSession
        manager.sendInput(InputEvent.Key(HidKeyMap.HID_LEFT_CTRL, down = true))
        manager.sendInput(InputEvent.Key(HidKeyMap.HID_A, down = true))
        manager.sendInput(InputEvent.MouseButton(InputEvent.BUTTON_LEFT, down = true))
        transport.sentInputs.clear()

        manager.disconnect()
        assertEquals(
            listOf(
                "123456789" to InputEvent.MouseButton(InputEvent.BUTTON_LEFT, down = false),
                "123456789" to InputEvent.Key(HidKeyMap.HID_A, down = false),
                "123456789" to InputEvent.Key(HidKeyMap.HID_LEFT_CTRL, down = false),
            ),
            transport.sentInputs,
        )

        // Reconnect, hold Alt, then receive terminal STATE_CLOSED -> must auto-release held keys
        transport.nextSessionId = "987654321"
        assertTrue(manager.connect(ConnectRequest(deviceId = "PEER12345", mode = ConnectRequest.MODE_CONTROL)).isSuccess)
        transport.sessionStatesFlow.emit(
            SessionStateEvent(
                sessionId = "987654321",
                role = SessionStateEvent.ROLE_UI,
                state = SessionStateEvent.STATE_CONNECTED,
            ),
        )
        managerScope.advanceUntilIdle()

        manager.sendInput(InputEvent.Key(HidKeyMap.HID_LEFT_ALT, down = true))
        transport.sentInputs.clear()

        transport.sessionStatesFlow.emit(
            SessionStateEvent(
                sessionId = "987654321",
                role = SessionStateEvent.ROLE_UI,
                state = SessionStateEvent.STATE_CLOSED,
            ),
        )
        managerScope.advanceUntilIdle()

        assertEquals(
            listOf("987654321" to InputEvent.Key(HidKeyMap.HID_LEFT_ALT, down = false)),
            transport.sentInputs,
        )

        manager.close()
    }

    @Test
    fun disconnectDuringInFlightConnectClosesLateSessionAndNeverAdoptsIt() = runTest {
        val transport = FakeNetTransport()
        val managerScope = TestScope(StandardTestDispatcher(testScheduler))
        lateinit var fakeDecoder: FakeDecoderPort
        val manager = DefaultControllerSessionManager(
            transport = transport,
            scope = managerScope,
            decoderFactory = { onIdr -> FakeDecoderPort(onIdr).also { fakeDecoder = it } },
        )
        try {
            managerScope.advanceUntilIdle()
            val gate = CompletableDeferred<Unit>()
            transport.connectScript.addLast(FakeNetTransport.ConnectStep(gate = gate, sessionId = "111111111"))

            var result: Result<String>? = null
            val connectJob = launch {
                result = manager.connect(ConnectRequest(deviceId = "PEER12345", mode = ConnectRequest.MODE_CONTROL))
            }
            managerScope.advanceUntilIdle()
            assertEquals(SessionStateEvent.STATE_CONNECTING, manager.state.value.connectionState)
            assertNull(manager.state.value.sessionId)

            // Foreground-service stop / user cancel while the native RPC is still in flight.
            manager.disconnect()
            assertEquals(ControllerSessionState.STATE_IDLE, manager.state.value.connectionState)
            assertNull(manager.state.value.sessionId)

            gate.complete(Unit)
            managerScope.advanceUntilIdle()
            assertTrue(connectJob.isCompleted)
            assertTrue(result?.isFailure == true)
            assertEquals(listOf("111111111"), transport.closedSessions)
            assertNull(manager.state.value.sessionId)
            assertEquals(ControllerSessionState.STATE_IDLE, manager.state.value.connectionState)
            assertNull(fakeDecoder.lastExpectedSessionId)

            // Late state events for the discarded session must not resurrect it in the UI.
            transport.sessionStatesFlow.emit(
                SessionStateEvent(
                    sessionId = "111111111",
                    role = SessionStateEvent.ROLE_UI,
                    state = SessionStateEvent.STATE_CONNECTED,
                ),
            )
            managerScope.advanceUntilIdle()
            assertEquals(ControllerSessionState.STATE_IDLE, manager.state.value.connectionState)
            assertFalse(manager.state.value.isConnected)
        } finally {
            manager.close()
        }
    }

    @Test
    fun lateConnectFailureAfterDisconnectDoesNotOverwriteIdleState() = runTest {
        val transport = FakeNetTransport()
        val managerScope = TestScope(StandardTestDispatcher(testScheduler))
        val manager = DefaultControllerSessionManager(
            transport = transport,
            scope = managerScope,
            decoderFactory = { onIdr -> FakeDecoderPort(onIdr) },
        )
        try {
            managerScope.advanceUntilIdle()
            val gate = CompletableDeferred<Unit>()
            transport.connectScript.addLast(
                FakeNetTransport.ConnectStep(gate = gate, failure = IllegalStateException("handshake timed out")),
            )
            var result: Result<String>? = null
            val job = launch {
                result = manager.connect(ConnectRequest(deviceId = "PEER12345", mode = ConnectRequest.MODE_CONTROL))
            }
            managerScope.advanceUntilIdle()
            assertEquals(SessionStateEvent.STATE_CONNECTING, manager.state.value.connectionState)

            manager.disconnect()
            gate.complete(Unit)
            managerScope.advanceUntilIdle()
            assertTrue(job.isCompleted)
            assertTrue(result?.isFailure == true)
            assertEquals(ControllerSessionState.STATE_IDLE, manager.state.value.connectionState)
            assertNull(manager.state.value.sessionId)
            assertNull(manager.state.value.errorMessage)
            assertTrue(transport.closedSessions.isEmpty())
        } finally {
            manager.close()
        }
    }

    @Test
    fun newerConnectAfterCancelSurvivesLateCompletionOfOldHandshake() = runTest {
        val transport = FakeNetTransport()
        val managerScope = TestScope(StandardTestDispatcher(testScheduler))
        lateinit var fakeDecoder: FakeDecoderPort
        val manager = DefaultControllerSessionManager(
            transport = transport,
            scope = managerScope,
            decoderFactory = { onIdr -> FakeDecoderPort(onIdr).also { fakeDecoder = it } },
        )
        try {
            managerScope.advanceUntilIdle()
            val gate = CompletableDeferred<Unit>()
            transport.connectScript.addLast(FakeNetTransport.ConnectStep(gate = gate, sessionId = "111111111"))
            var oldResult: Result<String>? = null
            val oldJob = launch {
                oldResult = manager.connect(ConnectRequest(deviceId = "PEER1", mode = ConnectRequest.MODE_CONTROL))
            }
            managerScope.advanceUntilIdle()
            assertEquals(1, transport.connectRequests.size)

            manager.disconnect()
            transport.nextSessionId = "222222222"
            val fresh = manager.connect(ConnectRequest(deviceId = "PEER2", mode = ConnectRequest.MODE_CONTROL))
            assertTrue(fresh.isSuccess)
            assertEquals("222222222", fresh.getOrNull())
            assertEquals("222222222", manager.state.value.sessionId)
            assertEquals(222222222uL, fakeDecoder.lastExpectedSessionId)

            // The old, cancelled handshake finally completes: it must be closed, not adopted.
            gate.complete(Unit)
            managerScope.advanceUntilIdle()
            assertTrue(oldJob.isCompleted)
            assertTrue(oldResult?.isFailure == true)
            assertEquals(listOf("111111111"), transport.closedSessions)
            assertEquals("222222222", manager.state.value.sessionId)
            // The fresh session is awaiting its session.state event; the old completion must not touch it.
            assertEquals(SessionStateEvent.STATE_CONNECTING, manager.state.value.connectionState)
            assertEquals("PEER2", manager.state.value.peerDeviceId)
            assertEquals(222222222uL, fakeDecoder.lastExpectedSessionId)
        } finally {
            manager.close()
        }
    }

    @Test
    fun cancelledCallerDuringConnectReleasesLateSessionAndResetsState() = runTest {
        val transport = FakeNetTransport()
        val managerScope = TestScope(StandardTestDispatcher(testScheduler))
        lateinit var fakeDecoder: FakeDecoderPort
        val manager = DefaultControllerSessionManager(
            transport = transport,
            scope = managerScope,
            decoderFactory = { onIdr -> FakeDecoderPort(onIdr).also { fakeDecoder = it } },
        )
        try {
            managerScope.advanceUntilIdle()
            val gate = CompletableDeferred<Unit>()
            transport.connectScript.addLast(FakeNetTransport.ConnectStep(gate = gate, sessionId = "111111111"))
            val caller = launch {
                runCatching {
                    manager.connect(ConnectRequest(deviceId = "PEER12345", mode = ConnectRequest.MODE_CONTROL))
                }
            }
            managerScope.advanceUntilIdle()
            assertEquals(SessionStateEvent.STATE_CONNECTING, manager.state.value.connectionState)

            // Activity teardown cancels the viewModelScope coroutine that owns the connect.
            caller.cancel()
            managerScope.advanceUntilIdle()
            // The blocking native call cannot be interrupted; the session id is only known once it returns.
            assertTrue(transport.closedSessions.isEmpty())

            gate.complete(Unit)
            managerScope.advanceUntilIdle()
            assertTrue(caller.isCompleted)
            assertTrue(caller.isCancelled)
            assertEquals(listOf("111111111"), transport.closedSessions)
            assertEquals(ControllerSessionState.STATE_IDLE, manager.state.value.connectionState)
            assertNull(manager.state.value.sessionId)
            assertNull(fakeDecoder.lastExpectedSessionId)
        } finally {
            manager.close()
        }
    }

    @Test
    fun disconnectDuringPairingLookupPreventsHandshakeFromStarting() = runTest {
        val transport = FakeNetTransport()
        val managerScope = TestScope(StandardTestDispatcher(testScheduler))
        val manager = DefaultControllerSessionManager(
            transport = transport,
            scope = managerScope,
            decoderFactory = { onIdr -> FakeDecoderPort(onIdr) },
        )
        try {
            managerScope.advanceUntilIdle()
            val gate = CompletableDeferred<Unit>()
            transport.nextJoinGate = gate
            var result: Result<String>? = null
            val job = launch {
                result = manager.connectByPairingCode("aB1234", mode = ConnectRequest.MODE_CONTROL)
            }
            managerScope.advanceUntilIdle()
            assertEquals(SessionStateEvent.STATE_CONNECTING, manager.state.value.connectionState)
            assertEquals(listOf("aB1234"), transport.lookedUpCodes)

            manager.disconnect()
            gate.complete(Unit)
            managerScope.advanceUntilIdle()
            assertTrue(job.isCompleted)
            assertTrue(result?.isFailure == true)
            assertTrue(transport.connectRequests.isEmpty())
            assertTrue(transport.closedSessions.isEmpty())
            assertEquals(ControllerSessionState.STATE_IDLE, manager.state.value.connectionState)
            assertNull(manager.state.value.sessionId)
        } finally {
            manager.close()
        }
    }
}
