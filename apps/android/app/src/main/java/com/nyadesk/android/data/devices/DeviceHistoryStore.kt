package com.nyadesk.android.data.devices

import android.content.Context
import com.nyadesk.android.core.ProtocolJson
import com.nyadesk.android.domain.devices.RecentDevice
import com.nyadesk.android.domain.devices.TargetInputKind
import com.nyadesk.android.domain.devices.classifyTargetInput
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
            // Never surface legacy recents that stored a reusable pairing-code secret.
            .filter { isPersistable(it) }
    }

    fun save(items: List<RecentDevice>) {
        runCatching {
            val persistable = items.filter { isPersistable(it) }
            val encoded = ProtocolJson.encodeToString(ListSerializer(RecentDevice.serializer()), persistable)
            prefs.edit().putString(KEY_RECENT_DEVICES, encoded).apply()
        }
    }

    /** Recents may only persist stable device IDs, never pairing codes / connect secrets. */
    private fun isPersistable(device: RecentDevice): Boolean =
        classifyTargetInput(device.target) == TargetInputKind.DEVICE_ID
}
