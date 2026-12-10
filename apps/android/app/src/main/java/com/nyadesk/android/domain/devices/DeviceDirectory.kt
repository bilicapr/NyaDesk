package com.nyadesk.android.domain.devices

import com.nyadesk.android.core.ConnectRequest
import kotlinx.serialization.Serializable

private const val MAX_RECENT_DEVICES = 10

enum class TargetInputKind {
    EMPTY,
    PAIRING_CODE,
    DEVICE_ID,
    INVALID,
}

@Serializable
data class RecentDevice(
    val target: String,
    val label: String = "",
    val lastUsedMs: Long = 0L,
    val lastMode: String = ConnectRequest.MODE_CONTROL,
    val favorite: Boolean = false,
    val alias: String = "",
) {
    val isDeviceId: Boolean get() = classifyTargetInput(target) == TargetInputKind.DEVICE_ID
}

/** Favorites and recent connections use stable device IDs. Legacy recent codes may still be present. */
internal fun orderRecentDevices(items: List<RecentDevice>): List<RecentDevice> {
    val (favorites, others) = items.sortedByDescending { it.lastUsedMs }.partition { it.favorite }
    return favorites + others.take(MAX_RECENT_DEVICES)
}

internal fun upsertRecentDevice(items: List<RecentDevice>, entry: RecentDevice): List<RecentDevice> {
    val (matching, others) = items.partition { sameTarget(it.target, entry.target) }
    return orderRecentDevices(listOf(entry.copy(favorite = matching.any { it.favorite }, alias = matching.firstOrNull()?.alias.orEmpty())) + others)
}

internal fun addFavoriteDevice(items: List<RecentDevice>, rawTarget: String, alias: String): List<RecentDevice> {
    val target = parseTargetInput(rawTarget)?.takeIf { it.kind == TargetInputKind.DEVICE_ID }?.value ?: return items
    val existing = items.firstOrNull { sameTarget(it.target, target) } ?: RecentDevice(target)
    return orderRecentDevices(items.filterNot { sameTarget(it.target, target) } + existing.copy(
        target = target, favorite = true, alias = alias.trim().take(40),
    ))
}
