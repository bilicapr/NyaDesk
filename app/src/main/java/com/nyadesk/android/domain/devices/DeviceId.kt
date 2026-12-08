package com.nyadesk.android.domain.devices


private const val DEVICE_ID_ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"

fun normalizeTargetInput(raw: String): String =
    raw.filterNot { it.isWhitespace() || it == '-' }.uppercase()

fun classifyTargetInput(raw: String): TargetInputKind {
    val clean = normalizeTargetInput(raw)
    if (clean.isEmpty()) return TargetInputKind.EMPTY
    if (clean.length == 6 && clean.all { it.isDigit() }) return TargetInputKind.PAIRING_CODE
    if (clean.length == 9 && clean.all { it in DEVICE_ID_ALPHABET }) return TargetInputKind.DEVICE_ID
    return TargetInputKind.INVALID
}

fun formatDeviceId(deviceId: String): String {
    val clean = normalizeTargetInput(deviceId)
    return if (clean.length == 9) {
        "${clean.substring(0, 3)} ${clean.substring(3, 6)} ${clean.substring(6, 9)}"
    } else {
        clean.ifBlank { "--- --- ---" }
    }
}

fun formatPairingCode(code: String): String {
    val clean = code.filter { it.isDigit() }
    return if (clean.length == 6) {
        "${clean.substring(0, 3)} ${clean.substring(3, 6)}"
    } else {
        clean
    }
}
