package com.nyadesk.android

import android.app.Application
import com.nyadesk.android.core.AppContainer

/**
 * Application entry point for NyaDesk Android, owning the process-wide [AppContainer].
 */
class NyaDeskApplication : Application() {
    lateinit var container: AppContainer
        private set

    override fun onCreate() {
        super.onCreate()
        AppLanguage.migrateAfterOsUpgrade(this)
        instance = this
        container = AppContainer(applicationContext)
        container.startAsync()
    }

    override fun onTerminate() {
        container.shutdown()
        super.onTerminate()
    }

    companion object {
        @Volatile
        private var instance: NyaDeskApplication? = null

        fun getInstance(): NyaDeskApplication =
            checkNotNull(instance) { "NyaDeskApplication has not been created yet" }
    }
}
