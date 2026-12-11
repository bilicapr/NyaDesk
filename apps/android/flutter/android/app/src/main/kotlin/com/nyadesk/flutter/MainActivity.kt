package com.nyadesk.flutter

import android.Manifest
import android.app.Activity
import android.app.PictureInPictureParams
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Rational
import android.view.KeyEvent
import androidx.activity.OnBackPressedCallback
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import com.nyadesk.android.NyaDeskApplication
import com.nyadesk.android.controller.ControllerForegroundService
import com.nyadesk.android.controller.PipWindowPolicy
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.launch

class MainActivity : FlutterFragmentActivity() {
    private var bridge: NyaDeskFlutterBridge? = null
    private var hostChannel: MethodChannel? = null
    private var remoteViews: RemoteSurfaceViewFactory? = null
    private var capturePending = false
    private var pendingAfterNotification: (() -> Unit)? = null
    private var pendingFilePick: ((Uri?) -> Unit)? = null

    // True between entering PiP and resuming full screen; destroying the Activity while
    // this remains set means the user dismissed the PiP window (session must end).
    private var pipDismissPending = false

    /**
     * While this phone is sharing, BACK from the remote peer must not finish the activity:
     * finishing unbinds the accessibility service and kills remote input. Android 13+
     * routes BACK through the OnBackPressedDispatcher, so onBackPressed alone is not enough.
     */
    private val hostBackCallback = object : OnBackPressedCallback(true) {
        override fun handleOnBackPressed() {
            if (isHostSharing()) {
                moveTaskToBack(true)
                return
            }
            isEnabled = false
            onBackPressedDispatcher.onBackPressed()
            isEnabled = true
        }
    }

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
        val action = pendingAfterNotification
        pendingAfterNotification = null
        action?.invoke()
    }
    private val openDocument = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        val action = pendingFilePick
        pendingFilePick = null
        action?.invoke(uri)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val container = (application as NyaDeskApplication).container
        val factory = RemoteSurfaceViewFactory(this, container.controllerSessionManager)
        remoteViews = factory
        flutterEngine.platformViewsController.registry.registerViewFactory(REMOTE_SURFACE_VIEW, factory)
        bridge = NyaDeskFlutterBridge(this, container, flutterEngine, factory)
        hostChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, HOST_CHANNEL).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "moveTaskToBack" -> result.success(moveTaskToBack(true))
                    else -> result.notImplemented()
                }
            }
        }
        onBackPressedDispatcher.addCallback(this, hostBackCallback)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        hostBackCallback.remove()
        hostChannel?.setMethodCallHandler(null)
        hostChannel = null
        bridge?.close()
        bridge = null
        remoteViews = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    internal fun requestScreenCapture() {
        if (capturePending) return
        capturePending = true
        withNotificationPermission { launchCapture() }
    }

    /**
     * Asks for POST_NOTIFICATIONS before a controller session starts so the keep-alive
     * notification (the only disconnect affordance while backgrounded) is visible on API 33+.
     */
    internal fun ensureNotificationPermission() {
        if (pendingAfterNotification != null) return
        withNotificationPermission { }
    }

    private fun withNotificationPermission(action: () -> Unit) {
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            pendingAfterNotification = action
            notifications.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            action()
        }
    }

    private fun launchCapture() {
        runCatching { capture.launch(getSystemService(MediaProjectionManager::class.java).createScreenCaptureIntent()) }
            .onFailure { capturePending = false; bridge?.captureDenied() }
    }

    internal fun openAccessibilitySettings() = startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))

    /** Opens the system document picker; null is delivered when the user backs out. */
    internal fun pickFileForSending(onPicked: (Uri?) -> Unit) {
        if (pendingFilePick != null) return
        pendingFilePick = onPicked
        runCatching { openDocument.launch(arrayOf("*/*")) }
            .onFailure {
                pendingFilePick = null
                onPicked(null)
            }
    }

    override fun onPostResume() {
        super.onPostResume()
        bridge?.resume()
        remoteViews?.resumeVideoSurface()
    }

    override fun onResume() {
        super.onResume()
        // Resuming while still in PiP (e.g. after a lock screen) keeps the pending flag.
        if (!isInPictureInPictureMode) pipDismissPending = false
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        bridge?.sendState()
    }

    override fun onStop() {
        bridge?.releaseInputs()
        if (!isInPictureInPictureMode) {
            if (pipDismissPending && isFinishing) {
                // PiP was closed (not expanded); onDestroy may follow later.
                pipDismissPending = false
                endSessionFromPip()
            } else if (!pipDismissPending) {
                // A plain background stop releases the decoder surface while the
                // foreground service keeps the session itself alive.
                remoteViews?.suspendVideoSurface()
            }
        }
        super.onStop()
    }

    override fun onUserLeaveHint() {
        enterPipIfPossible()
        super.onUserLeaveHint()
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        if (isInPictureInPictureMode) pipDismissPending = true
        bridge?.sendState()
    }

    override fun onDestroy() {
        if (pipDismissPending && !isChangingConfigurations) {
            // Closing the PiP window finishes the Activity without onResume: end the session.
            endSessionFromPip()
        }
        super.onDestroy()
    }

    private fun enterPipIfPossible(): Boolean {
        if (isInPictureInPictureMode) return false
        val state = (application as NyaDeskApplication).container.controllerSessionManager.state.value
        if (!PipWindowPolicy.canEnterPip(state)) return false
        val (width, height) = PipWindowPolicy.aspectRatio(state.videoWidth, state.videoHeight)
        val params = PictureInPictureParams.Builder()
            .setAspectRatio(Rational(width, height))
            .build()
        // Set before the transition so an onStop() racing the PiP callback does not
        // release the decoder surface.
        pipDismissPending = true
        val entered = runCatching { enterPictureInPictureMode(params) }.getOrDefault(false)
        if (!entered) pipDismissPending = false
        return entered
    }

    private fun endSessionFromPip() {
        val container = (application as NyaDeskApplication).container
        // The Activity (and its ViewModel scope) is being destroyed; use the process scope.
        container.appScope.launch {
            runCatching { container.controllerSessionManager.disconnect() }
            ControllerForegroundService.stop(container.appContext)
        }
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        // If the Flutter text field has focus, keep hardware keystrokes local to that field.
        if (remoteViews?.handleKey(event) == true) return true
        return super.dispatchKeyEvent(event)
    }

    override fun onBackPressed() {
        // While this phone is sharing, BACK from the remote peer must not finish the
        // activity: finishing unbinds the accessibility service and kills remote input.
        // The Flutter guard handles the primary path; this is the native fallback.
        if (isHostSharing()) {
            moveTaskToBack(true)
            return
        }
        super.onBackPressed()
    }

    private fun isHostSharing(): Boolean {
        val container = (application as NyaDeskApplication).container
        // A controller session owns the foreground route; let its own back handling run.
        if (container.controllerSessionManager.state.value.isActive) return false
        val state = container.hostSessionManager.state.value
        return state.enabled || state.activeViewers.isNotEmpty()
    }

    companion object {
        private const val HOST_CHANNEL = "nyadesk/host"
    }
}
