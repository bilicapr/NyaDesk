package com.nyadesk.android.controller

import com.nyadesk.android.core.ControllerSessionState
import com.nyadesk.android.core.SessionPermission
import com.nyadesk.android.core.SessionStateEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PipWindowPolicyTest {

    @Test
    fun landscapeVideoKeepsItsRatio() {
        val (width, height) = PipWindowPolicy.aspectRatio(1920, 1080)
        assertEquals(16f / 9f, width.toFloat() / height, 0.01f)
    }

    @Test
    fun ultraWideVideoIsClampedToWidestAllowedWindow() {
        val (width, height) = PipWindowPolicy.aspectRatio(5120, 1440)
        assertEquals(2.39f, width.toFloat() / height, 0.01f)
    }

    @Test
    fun tallVideoIsClampedToTallestAllowedWindow() {
        val (width, height) = PipWindowPolicy.aspectRatio(1080, 3840)
        assertEquals(1f / 2.39f, width.toFloat() / height, 0.01f)
    }

    @Test
    fun unknownVideoSizeFallsBackToWidescreen() {
        val (width, height) = PipWindowPolicy.aspectRatio(0, 0)
        assertEquals(16f / 9f, width.toFloat() / height, 0.01f)
    }

    @Test
    fun pipRequiresAConnectedViewableSession() {
        assertFalse(PipWindowPolicy.canEnterPip(ControllerSessionState()))
        val connected = ControllerSessionState(
            sessionId = "123456789",
            connectionState = SessionStateEvent.STATE_CONNECTED,
            permission = SessionPermission(view = true, control = false),
        )
        assertTrue(PipWindowPolicy.canEnterPip(connected))
        assertFalse(PipWindowPolicy.canEnterPip(connected.copy(permission = SessionPermission(view = false, control = false))))
    }
}
