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
)

/** Favorites are stable device IDs; transient pairing codes stay in the bounded history. */
internal fun orderRecentDevices(items: List<RecentDevice>): List<RecentDevice> {
    val (favorites, others) = items.sortedByDescending { it.lastUsedMs }.partition { it.favorite }
    return favorites + others.take(MAX_RECENT_DEVICES)
}

internal fun upsertRecentDevice(items: List<RecentDevice>, entry: RecentDevice): List<RecentDevice> {
    val (matching, others) = items.partition { it.target.equals(entry.target, ignoreCase = true) }
    return orderRecentDevices(listOf(entry.copy(favorite = matching.any { it.favorite }, alias = matching.firstOrNull()?.alias.orEmpty())) + others)
}

internal fun addFavoriteDevice(items: List<RecentDevice>, rawTarget: String, alias: String): List<RecentDevice> {
    if (classifyTargetInput(rawTarget) != TargetInputKind.DEVICE_ID) return items
    val target = normalizeTargetInput(rawTarget)
    val existing = items.firstOrNull { it.target == target } ?: RecentDevice(target)
    return orderRecentDevices(items.filterNot { it.target == target } + existing.copy(
        favorite = true, alias = alias.trim().take(40),
    ))
}
