package com.nyadesk.android.domain.devices

enum class PairingMode(val wireValue: String) {
    TEMPORARY("temporary"),
    CUSTOM("custom"),
    ;

    companion object {
        fun fromWire(value: String): PairingMode = entries.firstOrNull { it.wireValue == value } ?: TEMPORARY
    }
}

data class PairingSettings(
    val mode: PairingMode = PairingMode.TEMPORARY,
    val customCode: String = "",
) {
    val canApply: Boolean get() = mode == PairingMode.TEMPORARY || isPairingCode(customCode)
}
