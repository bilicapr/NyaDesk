package com.nyadesk.android.ui.viewmodel

import com.nyadesk.android.domain.devices.TargetInputKind
import com.nyadesk.android.domain.devices.RecentDevice
import com.nyadesk.android.domain.devices.classifyTargetInput
import com.nyadesk.android.domain.devices.formatDeviceId
import com.nyadesk.android.domain.devices.formatPairingCode
import com.nyadesk.android.domain.devices.orderRecentDevices
import com.nyadesk.android.domain.devices.upsertRecentDevice
import com.nyadesk.android.domain.devices.addFavoriteDevice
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
    fun favoriteSurvivesReconnectAndHistoryEviction() {
        val favorite = RecentDevice("23456789A", lastUsedMs = 1L, favorite = true)
        val history = (1..12).map { RecentDevice("%06d".format(it), lastUsedMs = it.toLong()) }
        val ordered = orderRecentDevices(history + favorite)
        assertEquals(11, ordered.size)
        assertEquals(favorite, ordered.first())
        assertEquals(12L, ordered[1].lastUsedMs)
        val updated = upsertRecentDevice(ordered, RecentDevice(favorite.target, lastUsedMs = 99L))
        assertEquals(favorite.copy(lastUsedMs = 99L), updated.first())
        assertEquals(1, updated.count { it.target == favorite.target })
    }

    @Test
    fun manualFavoritesRequireDeviceIdAndDoNotInventConnectionHistory() {
        assertTrue(addFavoriteDevice(emptyList(), "123456", "Lab").isEmpty())
        val saved = addFavoriteDevice(emptyList(), "abc def ghj", " Lab ").single()
        assertTrue(saved.favorite)
        assertEquals("ABCDEFGHJ", saved.target)
        assertEquals(0L, saved.lastUsedMs)
        val renamed = addFavoriteDevice(listOf(saved), "ABC-DEF-GHJ", "Studio")
        val connected = upsertRecentDevice(renamed, RecentDevice(saved.target, lastUsedMs = 10L)).single()
        assertEquals("Studio", connected.alias)
        assertTrue(connected.favorite)
        assertEquals(10L, connected.lastUsedMs)
    }

    @Test
    fun previouslySavedRecentDoesNotBecomeFavorite() {
        val old = com.nyadesk.android.core.ProtocolJson.decodeFromString(RecentDevice.serializer(), """{"target":"23456789A"}""")
        assertFalse(old.favorite)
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
