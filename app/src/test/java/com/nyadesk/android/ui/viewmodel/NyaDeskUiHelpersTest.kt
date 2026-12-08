package com.nyadesk.android.ui.viewmodel

import com.nyadesk.android.core.DeviceInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NyaDeskUiHelpersTest {

    @Test
    fun classifyTargetInput_detectsSixDigitPairingCode() {
        assertEquals(TargetInputKind.PAIRING_CODE, classifyTargetInput("123456"))
        assertEquals(TargetInputKind.PAIRING_CODE, classifyTargetInput("123 456"))
        assertEquals(TargetInputKind.PAIRING_CODE, classifyTargetInput("123-456"))
    }

    @Test
    fun classifyTargetInput_detectsNineCharBase32DeviceId() {
        assertEquals(TargetInputKind.DEVICE_ID, classifyTargetInput("23456789A"))
        assertEquals(TargetInputKind.DEVICE_ID, classifyTargetInput("abc def ghj"))
        assertEquals(TargetInputKind.DEVICE_ID, classifyTargetInput("XYZ-234-NPQ"))
    }

    @Test
    fun classifyTargetInput_rejectsInvalidOrAmbiguousChars() {
        assertEquals(TargetInputKind.EMPTY, classifyTargetInput("   "))
        // '0', '1', 'I', 'O' are excluded from NyaDesk Base32 alphabet
        assertEquals(TargetInputKind.INVALID, classifyTargetInput("01IOABCDE"))
        assertEquals(TargetInputKind.INVALID, classifyTargetInput("12345"))
        assertEquals(TargetInputKind.INVALID, classifyTargetInput("1234567"))
    }

    @Test
    fun formatters_produceExpectedGroupedStrings() {
        assertEquals("ABC DEF GHJ", formatDeviceId("abcdefghj"))
        assertEquals("--- --- ---", formatDeviceId(""))
        assertEquals("123 456", formatPairingCode("123456"))
        assertEquals("4:05", formatCountdown(245))
        assertEquals("0:00", formatCountdown(-10))
    }

    @Test
    fun settingsForm_syncsFromDeviceInfo() {
        val info = DeviceInfo(
            deviceId = "23456789A",
            serverUrl = "https://sig.example.com",
            stun = listOf("stun.cloudflare.com:3478", "stun.l.google.com:19302"),
            autoAccept = true,
            allowControl = false,
            fps = 120,
            bitrateKbps = 14000,
            resolution = "1080p",
            codec = "hevc",
            allowInsecureHttp = true,
            enableRelay = false,
            relayUrl = "wss://relay.example.com",
        )
        val form = SettingsFormState.fromDeviceInfo(info)
        assertEquals("https://sig.example.com", form.serverUrl)
        assertEquals("stun.cloudflare.com:3478\nstun.l.google.com:19302", form.stunServersText)
        assertTrue(form.autoAccept)
        assertFalse(form.allowControl)
        assertEquals(120, form.fps)
        assertEquals(14000, form.bitrateKbps)
        assertEquals("1080p", form.resolution)
        assertEquals("hevc", form.codec)
        assertTrue(form.allowInsecureHttp)
        assertFalse(form.enableRelay)
        assertEquals("wss://relay.example.com", form.relayUrl)
        assertFalse(form.isDirty)
    }
}
