package com.nyadesk.android.host

import com.nyadesk.android.core.ActiveHostViewer
import com.nyadesk.android.core.IncomingSessionEvent
import com.nyadesk.android.core.SessionPermission
import com.nyadesk.android.core.SessionStateEvent

/**
 * Pure session authorization & effective permission state machine matching
 * `NyaDesk/host/src/session.rs`.
 */
internal class ActiveHostSessionRecord(
    val sessionId: String,
    val sessionIdU64: ULong,
    val offer: IncomingSessionEvent,
    val allowControlPolicy: Boolean,
    var encoderConfig: HostEncoderConfig,
) {
    var accepted: Boolean = false
    var connected: Boolean = false
    var permission: SessionPermission? = null
    var transport: String = SessionStateEvent.TRANSPORT_QUIC
    var rttMs: Double = 0.0
    var relayQualityApplied: Boolean = false

    /** Accessibility service availability; without it control input cannot be injected. */
    var accessibilityEnabled: Boolean = true

    fun ready(): Boolean = accepted && connected

    fun effectivePermission(): SessionPermission {
        if (!ready()) return SessionPermission(view = false, control = false)
        val perm = permission
        val view = perm?.view ?: true
        val control = view && allowControlPolicy && accessibilityEnabled && (perm?.control == true)
        return SessionPermission(view = view, control = control)
    }

    /**
     * Caps initial capture quality once when connected over a relay link.
     * Never overrides subsequent explicit quality changes.
     */
    fun applyRelayInitialCapIfNeeded(): Boolean {
        if (relayQualityApplied) return false
        relayQualityApplied = true
        val cappedResolution = when (encoderConfig.resolutionPreset.lowercase()) {
            "540p" -> "540p"
            else -> AbrController.RELAY_INITIAL_RESOLUTION
        }
        encoderConfig = encoderConfig.copy(
            fps = minOf(encoderConfig.clampedFps, AbrController.RELAY_INITIAL_FPS),
            bitrateKbps = minOf(encoderConfig.bitrateKbps, AbrController.RELAY_INITIAL_BITRATE_KBPS),
            resolutionPreset = cappedResolution,
        )
        return true
    }

    fun toViewer(): ActiveHostViewer = ActiveHostViewer(
        sessionId = sessionId,
        peerDeviceId = offer.fromDeviceId,
        peerName = offer.fromName,
        peerPlatform = offer.fromPlatform,
        permission = effectivePermission(),
        transport = transport,
        rttMs = rttMs,
    )
}

internal sealed interface IncomingOfferDecision {
    data class Reject(val reason: String) : IncomingOfferDecision
    data object AwaitApproval : IncomingOfferDecision
    data class AutoAccept(val allowControl: Boolean) : IncomingOfferDecision
}

/**
 * Pure JVM-testable incoming host offer admission policy.
 */
internal object HostOfferPolicy {
    fun evaluate(
        offer: IncomingSessionEvent,
        hostEnabled: Boolean,
        projectionReady: Boolean,
        hasActiveOrPending: Boolean,
    ): IncomingOfferDecision = when {
        !hostEnabled || !projectionReady -> IncomingOfferDecision.Reject("Host screen sharing is not enabled")
        hasActiveOrPending -> IncomingOfferDecision.Reject("Host already has an active session")
        offer.fromDeviceId.isBlank() -> IncomingOfferDecision.Reject("Invalid peer identity")
        offer.fingerprint.isNotEmpty() && !isValidFingerprint(offer.fingerprint) ->
            IncomingOfferDecision.Reject("Invalid peer fingerprint")
        !offer.requiresApproval && !offer.autoAccept ->
            IncomingOfferDecision.Reject("Automatic acceptance is disabled")
        offer.requiresApproval -> IncomingOfferDecision.AwaitApproval
        else -> IncomingOfferDecision.AutoAccept(allowControl = offer.allowControl)
    }

    fun isValidFingerprint(fp: String): Boolean =
        fp.length == 64 && fp.all { ch -> ch in '0'..'9' || ch in 'a'..'f' || ch in 'A'..'F' }
}
