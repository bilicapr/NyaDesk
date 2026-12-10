package com.nyadesk.android.host

import com.nyadesk.android.core.IncomingSessionEvent
import com.nyadesk.android.core.SessionPermission
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class HostSessionStateMachineTest {

    private fun sampleOffer(): IncomingSessionEvent = IncomingSessionEvent(
        sessionId = "1001",
        fromDeviceId = "CTRL12345",
        fromName = "Desktop",
        fromPlatform = "windows",
        fingerprint = "a".repeat(64),
        autoAccept = true,
        requiresApproval = false,
        allowControl = true,
        fps = 60,
        bitrateKbps = 8000,
        resolution = "1080p",
        codec = "h264",
    )

    @Test
    fun acceptAndConnectGateEffectivePermissionsAndLocalViewCapCannotBeUpgraded() {
        val record = ActiveHostSessionRecord(
            sessionId = "1001",
            sessionIdU64 = 1001UL,
            offer = sampleOffer(),
            allowControlPolicy = false,
            encoderConfig = HostEncoderConfig(fps = 60, bitrateKbps = 8000, resolutionPreset = "1080p"),
        )

        assertEquals(SessionPermission(view = false, control = false), record.effectivePermission())

        record.connected = true
        assertEquals(SessionPermission(view = false, control = false), record.effectivePermission())

        record.accepted = true
        assertEquals(SessionPermission(view = true, control = false), record.effectivePermission())

        // Remote permission requests control=true, but local policy is view-only
        record.permission = SessionPermission(view = true, control = true)
        assertEquals(SessionPermission(view = true, control = false), record.effectivePermission())

        // Revoking view disables everything
        record.permission = SessionPermission(view = false, control = false)
        assertEquals(SessionPermission(view = false, control = false), record.effectivePermission())
    }

    @Test
    fun relayInitialCapAppliesOnceAndNeverClobbersLaterQualityChanges() {
        val record = ActiveHostSessionRecord(
            sessionId = "1001",
            sessionIdU64 = 1001UL,
            offer = sampleOffer(),
            allowControlPolicy = true,
            encoderConfig = HostEncoderConfig(fps = 60, bitrateKbps = 8000, resolutionPreset = "1080p"),
        )

        assertTrue(record.applyRelayInitialCapIfNeeded())
        assertEquals(AbrController.RELAY_INITIAL_FPS, record.encoderConfig.fps)
        assertEquals(AbrController.RELAY_INITIAL_BITRATE_KBPS, record.encoderConfig.bitrateKbps)
        assertEquals(AbrController.RELAY_INITIAL_RESOLUTION, record.encoderConfig.resolutionPreset)

        // User explicitly raises quality later; repeated connected state must NOT clobber it
        record.encoderConfig = record.encoderConfig.copy(fps = 60, bitrateKbps = 4000, resolutionPreset = "1080p")
        assertFalse(record.applyRelayInitialCapIfNeeded())
        assertEquals(60, record.encoderConfig.fps)
        assertEquals(4000, record.encoderConfig.bitrateKbps)
        assertEquals("1080p", record.encoderConfig.resolutionPreset)
    }

    @Test
    fun offerPolicyEnforcesEnablementBusyValidationAndApprovalFlow() {
        val offer = sampleOffer()

        // Host disabled or missing MediaProjection -> Reject
        assertTrue(
            HostOfferPolicy.evaluate(offer, hostEnabled = false, projectionReady = true, hasActiveOrPending = false)
                is IncomingOfferDecision.Reject,
        )
        assertTrue(
            HostOfferPolicy.evaluate(offer, hostEnabled = true, projectionReady = false, hasActiveOrPending = false)
                is IncomingOfferDecision.Reject,
        )

        // Busy host -> Reject
        assertTrue(
            HostOfferPolicy.evaluate(offer, hostEnabled = true, projectionReady = true, hasActiveOrPending = true)
                is IncomingOfferDecision.Reject,
        )

        // Invalid peer identity or bad fingerprint -> Reject
        assertTrue(
            HostOfferPolicy.evaluate(
                offer.copy(fromDeviceId = " "),
                hostEnabled = true,
                projectionReady = true,
                hasActiveOrPending = false,
            ) is IncomingOfferDecision.Reject,
        )
        assertTrue(
            HostOfferPolicy.evaluate(
                offer.copy(fingerprint = "not-64-hex"),
                hostEnabled = true,
                projectionReady = true,
                hasActiveOrPending = false,
            ) is IncomingOfferDecision.Reject,
        )

        // requiresApproval=true -> AwaitApproval
        assertEquals(
            IncomingOfferDecision.AwaitApproval,
            HostOfferPolicy.evaluate(
                offer.copy(requiresApproval = true, autoAccept = false),
                hostEnabled = true,
                projectionReady = true,
                hasActiveOrPending = false,
            ),
        )

        // requiresApproval=false & autoAccept=false -> Reject
        assertTrue(
            HostOfferPolicy.evaluate(
                offer.copy(requiresApproval = false, autoAccept = false),
                hostEnabled = true,
                projectionReady = true,
                hasActiveOrPending = false,
            ) is IncomingOfferDecision.Reject,
        )

        // requiresApproval=false & autoAccept=true -> AutoAccept respecting allowControl
        assertEquals(
            IncomingOfferDecision.AutoAccept(allowControl = true),
            HostOfferPolicy.evaluate(
                offer.copy(requiresApproval = false, autoAccept = true, allowControl = true),
                hostEnabled = true,
                projectionReady = true,
                hasActiveOrPending = false,
            ),
        )
        assertEquals(
            IncomingOfferDecision.AutoAccept(allowControl = false),
            HostOfferPolicy.evaluate(
                offer.copy(requiresApproval = false, autoAccept = true, allowControl = false),
                hostEnabled = true,
                projectionReady = true,
                hasActiveOrPending = false,
            ),
        )
    }

    @Test
    fun controlPermissionRequiresBothLocalPolicyAndSessionPermission() {
        val record = ActiveHostSessionRecord(
            sessionId = "1001",
            sessionIdU64 = 1001UL,
            offer = sampleOffer(),
            allowControlPolicy = true,
            encoderConfig = HostEncoderConfig(),
        )
        record.accepted = true
        record.connected = true

        // Before session.permission arrives, view=true but control=false
        assertEquals(SessionPermission(view = true, control = false), record.effectivePermission())

        // Once session.permission grants control=true, effective control becomes true
        record.permission = SessionPermission(view = true, control = true)
        assertEquals(SessionPermission(view = true, control = true), record.effectivePermission())

        // Revoking control drops control while keeping view
        record.permission = SessionPermission(view = true, control = false)
        assertEquals(SessionPermission(view = true, control = false), record.effectivePermission())
    }
}
