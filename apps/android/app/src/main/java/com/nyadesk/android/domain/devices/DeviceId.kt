package com.nyadesk.android.domain.devices

private const val DEVICE_ID_ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"

internal data class ConnectionTarget(val kind: TargetInputKind, val value: String)

private fun Char.isAsciiLetterOrDigit(): Boolean = this in 'A'..'Z' || this in 'a'..'z' || this in '0'..'9'

internal fun isPairingCode(value: String): Boolean = value.length == 6 && value.all { it.isAsciiLetterOrDigit() }

private fun String.withoutGrouping(): String = filterNot { it.isWhitespace() || it == '-' }

internal fun parseTargetInput(raw: String): ConnectionTarget? {
    val trimmed = raw.trim()
    // Custom codes are case-sensitive and must match the server's ASCII format exactly.
    if (isPairingCode(trimmed)) return ConnectionTarget(TargetInputKind.PAIRING_CODE, trimmed)

    val compact = trimmed.withoutGrouping()
    // Keep accepting the grouped numeric codes displayed by older clients.
    if (compact.length == 6 && compact.all { it in '0'..'9' }) {
        return ConnectionTarget(TargetInputKind.PAIRING_CODE, compact)
    }
    if (compact.length == 9 && compact.all { it.isAsciiLetterOrDigit() }) {
        val id = compact.uppercase()
        if (id.all { it in DEVICE_ID_ALPHABET }) return ConnectionTarget(TargetInputKind.DEVICE_ID, id)
    }
    return null
}

fun classifyTargetInput(raw: String): TargetInputKind =
    if (raw.isBlank()) TargetInputKind.EMPTY else parseTargetInput(raw)?.kind ?: TargetInputKind.INVALID

/** Device IDs are case-insensitive; pairing secrets are not. */
internal fun sameTarget(first: String, second: String): Boolean =
    first == second || parseTargetInput(first)?.let { it == parseTargetInput(second) } == true

fun formatDeviceId(deviceId: String): String {
    val id = deviceId.withoutGrouping().uppercase()
    return if (id.length == 9) id.chunked(3).joinToString(" ") else id.ifBlank { "--- --- ---" }
}

fun formatPairingCode(code: String): String =
    if (code.length == 6 && code.all { it in '0'..'9' }) code.chunked(3).joinToString(" ") else code
