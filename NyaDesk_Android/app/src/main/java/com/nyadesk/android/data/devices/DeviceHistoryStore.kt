package com.nyadesk.android.data.devices

import android.content.Context
import com.nyadesk.android.core.ProtocolJson
import com.nyadesk.android.domain.devices.RecentDevice
import kotlinx.serialization.builtins.ListSerializer

private const val PREFS_NAME = "nyadesk_ui_prefs"
private const val KEY_RECENT_DEVICES = "recent_devices_v1"

internal class DeviceHistoryStore(context: Context) {
    private val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun load(): List<RecentDevice> {
        val raw = prefs.getString(KEY_RECENT_DEVICES, null).orEmpty()
        if (raw.isBlank()) return emptyList()
        return runCatching {
            ProtocolJson.decodeFromString(ListSerializer(RecentDevice.serializer()), raw)
        }.getOrDefault(emptyList())
    }

    fun save(items: List<RecentDevice>) {
        runCatching {
            val encoded = ProtocolJson.encodeToString(ListSerializer(RecentDevice.serializer()), items)
            prefs.edit().putString(KEY_RECENT_DEVICES, encoded).apply()
        }
    }

}
