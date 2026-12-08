package com.nyadesk.android.data

import android.content.Context
import com.nyadesk.android.domain.appearance.ThemeMode
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

internal class AppearancePreferences(context: Context) {
    private val prefs = context.getSharedPreferences("nyadesk_appearance", Context.MODE_PRIVATE)
    private val current = MutableStateFlow(ThemeMode.fromStored(prefs.getString("theme_mode", null)))
    val mode = current.asStateFlow()

    fun select(mode: ThemeMode) {
        if (current.value == mode) return
        prefs.edit().putString("theme_mode", mode.name).apply()
        current.value = mode
    }
}
