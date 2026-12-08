package com.nyadesk.android.ui

import android.Manifest
import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.text.TextUtils
import android.view.KeyEvent
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.setValue
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.nyadesk.android.AppLanguage
import com.nyadesk.android.NyaDeskApplication
import com.nyadesk.android.controller.RemoteSurfaceView
import com.nyadesk.android.data.AppearancePreferences
import com.nyadesk.android.ui.navigation.NyaDeskAppRoot
import com.nyadesk.android.ui.theme.NyaDeskTheme
import com.nyadesk.android.ui.viewmodel.NyaDeskViewModel

class MainActivity : ComponentActivity() {

    private val appContainer by lazy {
        (application as NyaDeskApplication).container
    }

    private val viewModel: NyaDeskViewModel by viewModels {
        NyaDeskViewModel.factory(appContainer)
    }

    private var activeRemoteSurfaceView: RemoteSurfaceView? = null
    private val appearance by lazy { AppearancePreferences(applicationContext) }

    private val mediaProjectionLauncher =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
            val data = result.data
            if (result.resultCode == Activity.RESULT_OK && data != null) {
                viewModel.onMediaProjectionResult(result.resultCode, data)
            } else {
                viewModel.onMediaProjectionDenied()
            }
        }

    private val notificationPermissionLauncher =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { _ ->
            launchMediaProjectionPrompt()
        }

    override fun attachBaseContext(base: Context) {
        super.attachBaseContext(AppLanguage.contextFor(base))
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)

        setContent {
            val mode by appearance.mode.collectAsStateWithLifecycle()
            val dark = mode.isDark(isSystemInDarkTheme())
            SideEffect {
                WindowCompat.getInsetsController(window, window.decorView).apply {
                    isAppearanceLightStatusBars = !dark
                    isAppearanceLightNavigationBars = !dark
                }
            }
            NyaDeskTheme(darkTheme = dark) {
                NyaDeskAppRoot(
                    viewModel = viewModel,
                    themeMode = mode,
                    onThemeMode = appearance::select,
                    selectedLanguage = AppLanguage.selected(this),
                    onSelectLanguage = { AppLanguage.select(this, it) },
                    onRequestMediaProjection = { requestHostScreenCapture() },
                    onOpenAccessibilitySettings = { openAccessibilitySettings() },
                    onSurfaceViewAttached = { view -> activeRemoteSurfaceView = view },
                )
            }
        }
    }

    override fun onResume() {
        super.onResume()
        viewModel.updateAccessibilityStatus(isNyaDeskAccessibilityEnabled(this))
        viewModel.refreshDeviceInfo(silent = true)
    }

    override fun onStop() {
        if (!isChangingConfigurations) {
            viewModel.releaseAllInputs()
        }
        super.onStop()
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val remoteView = activeRemoteSurfaceView
        if (remoteView != null &&
            viewModel.uiState.value.controllerState.isConnected &&
            !isSystemNavigationKey(event.keyCode) &&
            remoteView.handleKeyEvent(event)
        ) {
            return true
        }
        return super.dispatchKeyEvent(event)
    }

    private fun isSystemNavigationKey(keyCode: Int): Boolean = when (keyCode) {
        KeyEvent.KEYCODE_BACK,
        KeyEvent.KEYCODE_HOME,
        KeyEvent.KEYCODE_VOLUME_UP,
        KeyEvent.KEYCODE_VOLUME_DOWN,
        KeyEvent.KEYCODE_VOLUME_MUTE,
        KeyEvent.KEYCODE_POWER,
        -> true
        else -> false
    }

    private fun requestHostScreenCapture() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS,
            ) != PackageManager.PERMISSION_GRANTED
        ) {
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
            return
        }
        launchMediaProjectionPrompt()
    }

    private fun launchMediaProjectionPrompt() {
        val manager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as? MediaProjectionManager
            ?: return
        mediaProjectionLauncher.launch(manager.createScreenCaptureIntent())
    }

    private fun openAccessibilitySettings() {
        val intent = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        runCatching { startActivity(intent) }
    }

    companion object {
        private const val ACCESSIBILITY_SERVICE_CLASS =
            "com.nyadesk.android.host.NyaDeskAccessibilityService"

        fun isNyaDeskAccessibilityEnabled(context: Context): Boolean {
            val enabledServices = Settings.Secure.getString(
                context.contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
            ).orEmpty()
            if (enabledServices.isBlank()) return false

            val expected = ComponentName(context.packageName, ACCESSIBILITY_SERVICE_CLASS)
            val splitter = TextUtils.SimpleStringSplitter(':')
            splitter.setString(enabledServices)
            while (splitter.hasNext()) {
                val entry = splitter.next()
                val component = ComponentName.unflattenFromString(entry)
                if (component != null && component == expected) {
                    return true
                }
            }
            return false
        }
    }
}
