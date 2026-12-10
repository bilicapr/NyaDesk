package com.nyadesk.android.net

import com.nyadesk.android.core.ConnectRequest
import com.nyadesk.android.core.ControlAction
import com.nyadesk.android.core.IncomingSessionEvent
import com.nyadesk.android.core.InputEnvelope
import com.nyadesk.android.core.InputEvent
import com.nyadesk.android.core.NetEvent
import com.nyadesk.android.core.SessionPermission
import com.nyadesk.android.core.SessionStateEvent
import com.nyadesk.android.core.SettingsUpdate
import com.nyadesk.android.core.VideoFrame
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer

class GoNetTransportTest {

    private class FakeNativeBackend : NativeBackend {
        var callback: NativeNetCallback? = null
        var stopped = false
        var networkChangedCount = 0
        val calls = mutableListOf<Triple<String, String, String>>()
        val sentVideos = mutableListOf<ByteArray>()
        val sentInputs = mutableListOf<String>()
        val droppedVideoHeaders = mutableListOf<ByteArray>()
        var fileCallback: NativeFileCallback? = null
        val fileBegins = mutableListOf<FileBegin>()
        val fileChunks = mutableListOf<ByteArray>()
        var fileEnded = false
        var fileCancelled = false
        var callHandler: (role: String, method: String, params: String) -> String = { _, _, _ ->
            """{"ok":true,"result":{}}"""
        }

        data class FileBegin(val transferId: String, val name: String, val size: Long, val sha256: String)

        override fun start(configJsonUtf8: ByteArray, callback: NativeNetCallback): Long {
            this.callback = callback
            return 42L
        }

        override fun stop(ctxPtr: Long) {
            stopped = true
        }

        override fun call(
            ctxPtr: Long,
            role: String,
            method: String,
            paramsJsonUtf8: ByteArray,
        ): ByteArray {
            val params = paramsJsonUtf8.decodeToString()
            calls += Triple(role, method, params)
            return callHandler(role, method, params).encodeToByteArray()
        }

        override fun sendVideoFrame(ctxPtr: Long, packet: ByteArray, offset: Int, length: Int): Boolean {
            sentVideos += packet.copyOfRange(offset, offset + length)
            return true
        }

        override fun sendVideoFrameDirect(
            ctxPtr: Long,
            buffer: ByteBuffer,
            offset: Int,
            length: Int,
        ): Boolean {
            val copy = ByteArray(length)
            val dup = buffer.duplicate()
            dup.position(offset)
            dup.get(copy, 0, length)
            sentVideos += copy
            return true
        }

        override fun sendInput(ctxPtr: Long, inputJsonUtf8: ByteArray): Boolean {
            sentInputs += inputJsonUtf8.decodeToString()
            return true
        }

        override fun notifyNetworkChanged(ctxPtr: Long) {
            networkChangedCount++
        }

        override fun setRoleActive(ctxPtr: Long, role: String, active: Boolean) {}

        override fun notifyVideoDropped(ctxPtr: Long, header: ByteArray) {
            droppedVideoHeaders += header.copyOf()
        }

        override fun setAudioCallback(ctxPtr: Long, callback: NativeAudioCallback?) {}

        override fun setFileCallback(ctxPtr: Long, callback: NativeFileCallback?) {
            fileCallback = callback
        }

        override fun fileSendBegin(
            ctxPtr: Long,
            transferId: String,
            name: String,
            size: Long,
            sha256Hex: String,
        ): Boolean {
            fileBegins += FileBegin(transferId, name, size, sha256Hex)
            return true
        }

        override fun fileSendChunk(ctxPtr: Long, data: ByteArray, length: Int): Boolean {
            fileChunks += data.copyOf(length)
            return true
        }

        override fun fileSendEnd(ctxPtr: Long): Boolean {
            fileEnded = true
            return true
        }

        override fun fileSendCancel(ctxPtr: Long): Boolean {
            fileCancelled = true
            return true
        }
    }

    @Test
    fun startDeviceInfoAndRpcMethods() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val backend = FakeNativeBackend()
        backend.callHandler = { _, method, _ ->
            when (method) {
                "device.info" -> """{"ok":true,"result":{"device_id":"23456789A","name":"Pixel 9","platform":"android","version":"0.2.1","server_connected":true,"fps":60,"bitrate_kbps":8000,"resolution":"auto","codec":"h264","enable_relay":true}}"""
                "pairing.create" -> """{"ok":true,"result":{"code":"654321","expires_at":1700000000000}}"""
                "pairing.join" -> """{"ok":true,"result":{"device_id":"ABCDEFGHJ","fingerprint":"deadbeef","online":true}}"""
                "session.connect" -> """{"ok":true,"result":{"session_id":"9876543210"}}"""
                "session.reject" -> """{"ok":false,"error":{"code":"SIGNAL_REJECTED","message":"already closed"}}"""
                else -> """{"ok":true,"result":{}}"""
            }
        }

        val transport = GoNetTransport(backend = backend, networkMonitor = null, ioDispatcher = dispatcher)
        val info = transport.start("/data/user/0/com.nyadesk.android/files/nyadesk", "Pixel 9").getOrThrow()
        assertTrue(transport.isRunning.value)
        assertEquals("23456789A", info.deviceId)
        assertEquals("android", info.platform)

        val pairing = transport.createPairing().getOrThrow()
        assertEquals("654321", pairing.code)

        val peer = transport.joinPairing("654321").getOrThrow()
        assertEquals("ABCDEFGHJ", peer.deviceId)

        val sid = transport.connect(ConnectRequest(deviceId = "ABCDEFGHJ", pairingCode = "654321")).getOrThrow()
        assertEquals("9876543210", sid)

        transport.acceptSession(sid, SessionPermission(view = true, control = true)).getOrThrow()
        transport.sendControl(sid, ControlAction.forceIdr()).getOrThrow()
        transport.sendControl(sid, ControlAction.monitorPower(true)).getOrThrow()
        transport.updateSettings(SettingsUpdate(fps = 30, codec = "hevc")).getOrThrow()
        transport.closeSession(sid).getOrThrow()

        val rejErr = transport.rejectSession(sid, "busy")
        assertTrue(rejErr.isFailure)
        val protoEx = rejErr.exceptionOrNull() as ProtocolException
        assertEquals("SIGNAL_REJECTED", protoEx.protocolError.code)

        // Verify closeSession & sendControl pass empty role for role-agnostic routing.
        assertEquals("", backend.calls.last { it.second == "session.close" }.first)
        assertEquals("", backend.calls.last { it.second == "session.control" }.first)
        val monitorControl = backend.calls.last { it.second == "session.control" }.third
        assertTrue(monitorControl.contains(""""action":"monitor_power""""))
        assertTrue(monitorControl.contains(""""off":true"""))

        transport.notifyNetworkChanged()
        assertEquals(1, backend.networkChangedCount)

        transport.stop()
        assertTrue(backend.stopped)
        assertFalse(transport.isRunning.value)
    }

    @Test
    fun deduplicatesHostMirroredEventsAndRoutesVideoAndInput() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val backend = FakeNativeBackend()
        val transport = GoNetTransport(backend = backend, networkMonitor = null, ioDispatcher = dispatcher)
        transport.start("/tmp/nyadesk", "Pixel").getOrThrow()

        val stateCollected = mutableListOf<SessionStateEvent>()
        val incomingCollected = mutableListOf<IncomingSessionEvent>()

        val stateJob = async(dispatcher) {
            transport.sessionStates.first().also { stateCollected += it }
        }
        val incomingJob = async(dispatcher) {
            transport.incomingSessions.first().also { incomingCollected += it }
        }
        val videoJob = async(dispatcher) {
            transport.inboundVideoFrames.first()
        }
        val inputJob = async(dispatcher) {
            transport.inboundInputEvents.first()
        }
        testScheduler.runCurrent()

        val cb = backend.callback!!

        // UI mirror of session.incoming must be skipped; host payload is emitted once.
        cb.onNativeEvent(
            "ui",
            "session.incoming",
            """{"session_id":"101","from_device_id":"PEER12345","requires_approval":true}""".encodeToByteArray(),
        )
        cb.onNativeEvent(
            "host",
            "session.incoming",
            """{"session_id":"101","from_device_id":"PEER12345","from_name":"Laptop","fps":60,"codec":"h264","requires_approval":true}""".encodeToByteArray(),
        )

        // UI mirror of a host session's session.state must be skipped; host event is emitted once.
        cb.onNativeEvent(
            "ui",
            "session.state",
            """{"session_id":"101","role":"host","state":"connected","transport":"quic"}""".encodeToByteArray(),
        )
        cb.onNativeEvent(
            "host",
            "session.state",
            """{"session_id":"101","role":"host","state":"connected","transport":"quic"}""".encodeToByteArray(),
        )

        // Device status updates StateFlow directly.
        cb.onNativeEvent("ui", "device.status", """{"online":true}""".encodeToByteArray())
        assertTrue(transport.deviceStatus.value.online)

        // Video frame round-trip RX.
        val sampleFrame = VideoFrame(
            sessionId = 101UL,
            seq = 7UL,
            flags = VideoFrame.buildFlags(keyframe = true, config = true, codecId = VideoFrame.CODEC_H264, bt709 = true),
            screen = 0,
            width = 1920,
            height = 1080,
            ptsUs = 42000UL,
            nal = byteArrayOf(0, 0, 0, 1, 0x65, 0x11),
        )
        cb.onNativeVideoFrame(sampleFrame.toBytes())

        // Inbound host input event (including multi-byte UTF-8 text).
        cb.onNativeInputEvent("""{"session_id":"101","event":{"kind":"key_text","text":"你好🎉"}}""".encodeToByteArray())

        // Outbound TX fast paths.
        assertTrue(transport.sendVideoFrame(sampleFrame))
        assertArrayEquals(sampleFrame.toBytes(), backend.sentVideos.single())
        assertTrue(transport.sendInput("101", InputEvent.Key(code = 4, down = true)))
        assertTrue(backend.sentInputs.single().contains("\"kind\":\"key\""))

        testScheduler.advanceUntilIdle()
        assertEquals("Laptop", incomingJob.await().fromName)
        assertEquals("host", stateJob.await().role)
        assertEquals(sampleFrame, videoJob.await())
        val gotInput = inputJob.await()
        assertEquals(InputEnvelope("101", InputEvent.KeyText("你好🎉")), gotInput)

        // Verify network.changed event emits on unified events flow.
        val netChangedJob = async(dispatcher) { transport.events.first() }
        testScheduler.runCurrent()
        cb.onNativeEvent("", "network.changed", """{"ok":true}""".encodeToByteArray())
        testScheduler.advanceUntilIdle()
        assertEquals(NetEvent.NetworkChanged, netChangedJob.await())

        transport.stop()
    }

    @Test
    fun routesFileTransferCallsAndEvents() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val backend = FakeNativeBackend()
        val transport = GoNetTransport(backend = backend, networkMonitor = null, ioDispatcher = dispatcher)
        transport.start("/tmp/nyadesk", "Pixel").getOrThrow()

        val events = mutableListOf<Triple<Long, String, String>>()
        transport.setFileListener { sessionId, action, payload ->
            events += Triple(sessionId, action, payload.decodeToString())
        }
        val callback = backend.fileCallback ?: error("file callback not registered")
        callback.onNativeFileEvent(7L, "file_accept", """{"transfer_id":"t1"}""".encodeToByteArray())
        assertEquals(Triple(7L, "file_accept", """{"transfer_id":"t1"}"""), events.single())

        val sha = "a".repeat(64)
        assertTrue(transport.fileSendBegin("t1", "a.txt", 3L, sha))
        assertEquals(FakeNativeBackend.FileBegin("t1", "a.txt", 3L, sha), backend.fileBegins.single())
        assertTrue(transport.fileSendChunk(byteArrayOf(1, 2, 3), 3))
        assertArrayEquals(byteArrayOf(1, 2, 3), backend.fileChunks.single())
        assertFalse(transport.fileSendChunk(byteArrayOf(1), 2))
        assertTrue(transport.fileSendEnd())
        assertTrue(backend.fileEnded)
        assertTrue(transport.fileSendCancel())
        assertTrue(backend.fileCancelled)

        transport.stop()
    }
}
