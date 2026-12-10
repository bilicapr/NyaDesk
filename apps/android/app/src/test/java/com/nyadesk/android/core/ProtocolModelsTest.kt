package com.nyadesk.android.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ProtocolModelsTest {

    @Test
    fun inputEventJsonMatchesProtocolV02() {
        val key = InputEvent.Key(code = HidKeyMap.HID_A, down = true)
        assertEquals("""{"kind":"key","code":4,"down":true}""", key.toJson())
        assertEquals(key, InputEvent.fromJson(key.toJson()))

        val move = InputEvent.MouseMove(x = 0.5, y = 0.25, screen = 0)
        val moveJson = move.toJson()
        assertTrue(moveJson.contains(""""kind":"mouse_move""""))
        assertTrue(moveJson.contains(""""screen":0"""))
        assertEquals(move, InputEvent.fromJson(moveJson))

        val btn = InputEvent.MouseButton(button = InputEvent.BUTTON_LEFT, down = true)
        assertEquals("""{"kind":"mouse_button","button":1,"down":true}""", btn.toJson())

        val wheel = InputEvent.Wheel(dx = 0.0, dy = -1.0)
        assertEquals(wheel, InputEvent.fromJson(wheel.toJson()))

        val text = InputEvent.KeyText(text = "你好")
        assertEquals("""{"kind":"key_text","text":"你好"}""", text.toJson())
        assertEquals(text, InputEvent.fromJson(text.toJson()))

        val envelope = InputEnvelope(sessionId = "123456789", event = key)
        val envJson = envelope.toJson()
        assertEquals("""{"session_id":"123456789","event":{"kind":"key","code":4,"down":true}}""", envJson)
        assertEquals(envelope, InputEnvelope.fromJson(envJson))
    }

    @Test
    fun sessionStateAndNetFeedbackDecodeFromGoJson() {
        val stateJson = """
            {"session_id":"9876543210","role":"ui","state":"failed","transport":"relay","addr":"1.2.3.4:443","error":{"code":"PROBE_TIMEOUT","message":"timed out"},"recoverable":true,"unknown_future_field":123}
        """.trimIndent()
        val parsed = ProtocolJson.decodeFromString(SessionStateEvent.serializer(), stateJson)
        assertEquals("9876543210", parsed.sessionId)
        assertEquals("ui", parsed.role)
        assertEquals(SessionStateEvent.STATE_FAILED, parsed.state)
        assertEquals(SessionStateEvent.TRANSPORT_RELAY, parsed.transport)
        assertEquals("PROBE_TIMEOUT", parsed.error?.code)
        assertTrue(parsed.recoverable)
        assertTrue(parsed.isTerminal)

        val fbJson = """
            {"session_id":"9876543210","rtt_ms":24.5,"write_ms":1.2,"video_queue_len":3,"dropped":7,"congested":true}
        """.trimIndent()
        val fb = ProtocolJson.decodeFromString(NetFeedbackEvent.serializer(), fbJson)
        assertEquals(24.5, fb.rttMs, 0.001)
        assertEquals(3, fb.videoQueueLen)
        assertEquals(7L, fb.dropped)
        assertTrue(fb.congested)
    }

    @Test
    fun monitorPowerControlSerializesOffFlag() {
        val action = ControlAction.monitorPower(true)
        assertEquals(
            """{"action":"monitor_power","off":true}""",
            ProtocolJson.encodeToString(ControlAction.serializer(), action),
        )
        val restored = ProtocolJson.decodeFromString(
            ControlAction.serializer(),
            """{"action":"monitor_power","off":false}""",
        )
        assertEquals(false, restored.off)
        assertNull(ControlAction.forceIdr().off)
    }

    @Test
    fun sessionIdCodecConvertsDecimalStringAndU64() {
        val id = 18446744073709551615UL
        val str = SessionIdCodec.formatU64(id)
        assertEquals("18446744073709551615", str)
        assertEquals(id, SessionIdCodec.parseU64(str))
        assertEquals(42UL, SessionIdCodec.parseU64("42"))

        // Reject zero, leading zeros, signs, empty, or non-numeric strings per protocol.md §4
        assertNull(SessionIdCodec.parseU64("0"))
        assertNull(SessionIdCodec.parseU64("00"))
        assertNull(SessionIdCodec.parseU64("042"))
        assertNull(SessionIdCodec.parseU64("+42"))
        assertNull(SessionIdCodec.parseU64(""))
        assertNull(SessionIdCodec.parseU64("abc"))
    }
}
