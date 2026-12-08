package com.nyadesk.android.ui.viewmodel

import com.nyadesk.android.core.SettingsUpdate
import com.nyadesk.android.domain.devices.PairingMode
import com.nyadesk.android.domain.devices.PairingSettings
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class LiveSettingsEditorTest {
    @Test fun coalescesTypingButDoesNotDelayOrOverwriteAnUnrelatedSwitch() = runTest {
        val writes = mutableListOf<SettingsUpdate>()
        var shown = SettingsFormState()
        val editor = LiveSettingsEditor(this, { writes += it; Result.success(Unit) }, { shown = it }, { throw it })
        editor.edit { it.copy(serverUrl = "https:") }
        editor.edit { it.copy(autoAccept = true) }
        runCurrent()
        assertEquals(listOf(SettingsUpdate(autoAccept = true)), writes)
        editor.edit { it.copy(serverUrl = "https://one.example") }
        editor.edit { it.copy(serverUrl = "https://two.example/") }
        advanceUntilIdle()
        assertEquals(listOf(SettingsUpdate(autoAccept = true), SettingsUpdate(serverUrl = "https://two.example")), writes)
        assertTrue(shown.autoAccept)
        assertFalse(validEndpoint("https://", false))
        assertFalse(validEndpoint("", false))
        assertTrue(validEndpoint("", true))
        assertFalse(validEndpoint("http://user:pass@example.com/", false))
    }

    @Test fun customModeAndCodeAreSentInOneDebouncedCaseSensitivePatch() = runTest {
        val writes = mutableListOf<SettingsUpdate>()
        val editor = LiveSettingsEditor(this, { writes += it; Result.success(Unit) }, {}, { throw it })
        editor.edit { it.copy(pairing = PairingSettings(PairingMode.CUSTOM, "aB1")) }
        advanceUntilIdle()
        assertTrue(writes.isEmpty())
        editor.edit { it.copy(pairing = PairingSettings(PairingMode.CUSTOM, "aB1234")) }
        editor.edit { it.copy(pairing = PairingSettings(PairingMode.CUSTOM, "aB123.")) }
        advanceUntilIdle()
        assertTrue(writes.isEmpty())
        editor.edit { it.copy(pairing = PairingSettings(PairingMode.CUSTOM, "aBc123")) }
        advanceUntilIdle()
        assertEquals(listOf(SettingsUpdate(pairingMode = "custom", pairingCustomCode = "aBc123")), writes)
    }

    @Test fun rejectedWriteRestoresOnlyItsOwnFieldAndIgnoresStaleReads() = runTest {
        var shown = SettingsFormState()
        var failures = 0
        val editor = LiveSettingsEditor(this, { if (it.fps != null) Result.failure(Exception("offline")) else Result.success(Unit) },
            { shown = it }, { failures++ })
        editor.sync(editor.revision, SettingsFormState(fps = 30))
        val oldRead = editor.revision
        editor.edit { it.copy(fps = 120) }
        editor.edit { it.copy(codec = "hevc") }
        advanceUntilIdle()
        editor.sync(oldRead, SettingsFormState())
        assertEquals(1, failures)
        assertEquals(30, shown.fps)
        assertEquals("hevc", shown.codec)
    }

    @Test fun inFlightWriteCannotRollbackNewerInput() = runTest {
        val gate = CompletableDeferred<Unit>()
        val writes = mutableListOf<Int>()
        var shown = SettingsFormState()
        val editor = LiveSettingsEditor(this, { patch ->
            writes += patch.fps!!
            if (writes.size == 1) { gate.await(); Result.failure(Exception("old")) } else Result.success(Unit)
        }, { shown = it }, { throw it })
        editor.edit { it.copy(fps = 30) }
        runCurrent()
        editor.edit { it.copy(fps = 90) }
        runCurrent()
        assertEquals(listOf(30), writes)
        gate.complete(Unit)
        advanceUntilIdle()
        assertEquals(listOf(30, 90), writes)
        assertEquals(90, shown.fps)
    }
}
