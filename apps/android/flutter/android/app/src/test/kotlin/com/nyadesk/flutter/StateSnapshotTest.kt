package com.nyadesk.flutter

import com.nyadesk.android.core.ControllerSessionState
import org.junit.Assert.assertEquals
import org.junit.Test

class StateSnapshotTest {

    @Test
    fun controllerSnapshotExposesPeerPlatform() {
        val snapshot = controllerSnapshot(
            ControllerSessionState(
                sessionId = "42",
                peerPlatform = "Android",
                connectionState = "connected",
            ),
        )
        assertEquals("42", snapshot["sessionId"])
        assertEquals("Android", snapshot["peerPlatform"])
        assertEquals("connected", snapshot["state"])
    }

    @Test
    fun controllerSnapshotKeepsEmptyPlatformForOlderPeers() {
        val snapshot = controllerSnapshot(ControllerSessionState())
        assertEquals("", snapshot["peerPlatform"])
    }
}
