package com.nyadesk.android

import android.app.Activity
import android.app.LocaleManager
import android.content.Context
import android.content.SharedPreferences
import android.content.res.Configuration
import android.os.Build
import android.os.LocaleList
import java.util.Locale

/** Android 13+ owns the preference; earlier versions use a per-app resource override. */
object AppLanguage {
    private const val PREFS = "nyadesk_language"
    private const val KEY = "language_tag"
    val choices = listOf("zh-Hans" to "简体中文", "zh-Hant" to "繁體中文", "en" to "English", "ja" to "日本語")

    private fun prefs(context: Context) = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun selected(context: Context): String = if (Build.VERSION.SDK_INT >= 33) {
        context.getSystemService(LocaleManager::class.java).applicationLocales.toLanguageTags()
    } else {
        prefs(context).getString(KEY, "").orEmpty()
    }

    fun contextFor(base: Context): Context {
        if (Build.VERSION.SDK_INT >= 33) return base
        val tag = selected(base)
        if (tag.isEmpty()) return base
        val override = Configuration().apply { setLocale(Locale.forLanguageTag(tag)) }
        return base.createConfigurationContext(override)
    }

    fun select(activity: Activity, tag: String) {
        require(tag.isEmpty() || choices.any { it.first == tag })
        if (tag == selected(activity)) return
        if (Build.VERSION.SDK_INT >= 33) {
            activity.getSystemService(LocaleManager::class.java).applicationLocales = LocaleList.forLanguageTags(tag)
        } else {
            prefs(activity).edit().putString(KEY, tag).apply()
            activity.recreate()
        }
    }

    /** Framework changes arrive via onConfigurationChanged. Only legacy services need a listener. */
    fun observeLegacyChanges(context: Context, onChanged: () -> Unit): () -> Unit {
        if (Build.VERSION.SDK_INT >= 33) return {}
        val store = prefs(context)
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == KEY) onChanged()
        }
        store.registerOnSharedPreferenceChangeListener(listener)
        return { store.unregisterOnSharedPreferenceChangeListener(listener) }
    }

    fun migrateAfterOsUpgrade(context: Context) {
        if (Build.VERSION.SDK_INT < 33) return
        val legacy = prefs(context)
        val tag = legacy.getString(KEY, null) ?: return
        val manager = context.getSystemService(LocaleManager::class.java)
        if (manager.applicationLocales.isEmpty && choices.any { it.first == tag }) {
            manager.applicationLocales = LocaleList.forLanguageTags(tag)
        }
        legacy.edit().remove(KEY).apply()
    }
}
