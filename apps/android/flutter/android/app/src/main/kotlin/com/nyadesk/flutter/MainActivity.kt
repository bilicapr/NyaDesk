package com.nyadesk.flutter

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.provider.Settings
import android.view.KeyEvent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import com.nyadesk.android.NyaDeskApplication
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterFragmentActivity() {
    private var bridge: NyaDeskFlutterBridge? = null
    private var remoteViews: RemoteSurfaceViewFactory? = null
    private var capturePending = false

    private val capture = registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
        capturePending = false
        val data = result.data
        if (result.resultCode == Activity.RESULT_OK && data != null) {
            bridge?.captureGranted(result.resultCode, data)
        } else {
            bridge?.captureDenied()
        }
    }
    private val notifications = registerForActivityResult(ActivityResultContracts.RequestPermission()) {
        launchCapture()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val container = (application as NyaDeskApplication).container
        val factory = RemoteSurfaceViewFactory(this, container.controllerSessionManager)
        remoteViews = factory
        flutterEngine.platformViewsController.registry.registerViewFactory(REMOTE_SURFACE_VIEW, factory)
        bridge = NyaDeskFlutterBridge(this, container, flutterEngine, factory)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        bridge?.close()
        bridge = null
        remoteViews = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    internal fun requestScreenCapture() {
        if (capturePending) return
        capturePending = true
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            launchCapture()
        }
    }

    private fun launchCapture() {
        runCatching { capture.launch(getSystemService(MediaProjectionManager::class.java).createScreenCaptureIntent()) }
            .onFailure { capturePending = false; bridge?.captureDenied() }
    }

    internal fun openAccessibilitySettings() = startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))

    override fun onPostResume() {
        super.onPostResume()
        bridge?.resume()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        bridge?.sendState()
    }

    override fun onStop() {
        bridge?.releaseInputs()
        super.onStop()
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        // If the Flutter text field has focus, keep hardware keystrokes local to that field.
        if (remoteViews?.handleKey(event) == true) return true
        return super.dispatchKeyEvent(event)
    }
}
