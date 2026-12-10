package com.nyadesk.android.controller

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.os.Build
import android.os.IBinder
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import com.nyadesk.android.AppLanguage
import com.nyadesk.android.NyaDeskApplication
import com.nyadesk.android.R
import com.nyadesk.android.core.ControllerSessionManager
import com.nyadesk.android.core.ControllerSessionState
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Keeps the controller session alive while the app is in the background.
 *
 * The native network engine and the video decoder live in this process; without a
 * foreground service the system would freeze or reclaim them as soon as the Activity
 * stops. The notification offers a single "Disconnect" action and mirrors the session
 * label while connected.
 *
 * Service type: `specialUse`. The session is an interactive remote-desktop stream:
 * not `mediaPlayback` (Android 15 requires an active MediaSession, and there is no
 * media session or audio here), not `dataSync` (Android 15 imposes a 6-hour timeout).
 * The manifest declares the required subtype property and permission.
 */
class ControllerForegroundService : Service() {

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var watcher: Job? = null
    private var watchdog: Job? = null
    private var stopObservingLanguage: (() -> Unit)? = null
    private var foregroundStarted = false
    private var sawSessionPhase = false
    private var lastStartId = 0
    private var lastNotificationText: String? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        stopObservingLanguage = AppLanguage.observeLegacyChanges(this, ::refreshNotificationLanguage)
        ensureNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> disconnectAndStop(startId)
            else -> beginKeepingAlive(startId)
        }
        return START_NOT_STICKY
    }

    private fun beginKeepingAlive(startId: Int) {
        lastStartId = startId
        ensureNotificationChannel()
        startForegroundCompat()
        // A new start request always wins: re-arm the watcher/watchdog so a previous
        // session's terminal state cannot tear down the new one.
        watcher?.cancel()
        watchdog?.cancel()
        sawSessionPhase = false
        watcher = scope.launch { watchSession() }
        // The service is started just before the transport handshake; if no session
        // phase ever appears it must not linger in the notification shade forever.
        watchdog = scope.launch {
            delay(START_GRACE_MS)
            if (!sawSessionPhase) {
                Log.i(TAG, "No session phase observed; stopping keep-alive service")
                stopForegroundCompat()
                stopSelf(lastStartId)
            }
        }
    }

    private suspend fun watchSession() {
        val manager = controllerManager()
        if (manager == null) {
            stopForegroundCompat()
            stopSelf()
            return
        }
        manager.state.collect { state ->
            if (state.connectionState != ControllerSessionState.STATE_IDLE) sawSessionPhase = true
            updateNotification(state)
            if (ControllerServicePolicy.shouldStop(state)) {
                Log.i(TAG, "Controller session ended; stopping keep-alive service")
                stopForegroundCompat()
                stopSelf(lastStartId)
            }
        }
    }

    private fun disconnectAndStop(stopStartId: Int) {
        watchdog?.cancel()
        watcher?.cancel()
        val manager = controllerManager()
        if (manager == null) {
            stopForegroundCompat()
            stopSelf(stopStartId)
            return
        }
        // Keep the service (and its process) alive until the transport close completes.
        scope.launch {
            withTimeoutOrNull(DISCONNECT_TIMEOUT_MS) { runCatching { manager.disconnect() } }
            stopForegroundCompat()
            stopSelf(stopStartId)
        }
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        // Removing the app from Recents ends the session; it must not linger unattended.
        watcher?.cancel()
        watchdog?.cancel()
        val manager = controllerManager()
        if (manager == null) {
            stopForegroundCompat()
            stopSelf()
        } else {
            scope.launch {
                withTimeoutOrNull(DISCONNECT_TIMEOUT_MS) { runCatching { manager.disconnect() } }
                stopForegroundCompat()
                stopSelf()
            }
        }
        super.onTaskRemoved(rootIntent)
    }

    private fun controllerManager(): ControllerSessionManager? =
        (application as? NyaDeskApplication)?.container?.controllerSessionManager

    private fun startForegroundCompat() {
        if (foregroundStarted) return
        // specialUse only exists from API 34; earlier releases do not take a type.
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
        } else {
            0
        }
        try {
            ServiceCompat.startForeground(this, NOTIFICATION_ID, buildNotification(null), type)
            foregroundStarted = true
        } catch (e: Exception) {
            Log.e(TAG, "startForeground(SPECIAL_USE) failed: ${e.message}", e)
            stopSelf()
        }
    }

    private fun stopForegroundCompat() {
        foregroundStarted = false
        runCatching { ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE) }
    }

    private fun updateNotification(state: ControllerSessionState) {
        if (!foregroundStarted) return
        val text = notificationText(state)
        if (text == lastNotificationText) return
        lastNotificationText = text
        val manager = getSystemService(NotificationManager::class.java) ?: return
        runCatching { manager.notify(NOTIFICATION_ID, buildNotification(state)) }
    }

    private fun notificationText(state: ControllerSessionState?): String {
        val strings = AppLanguage.contextFor(this)
        val label = state?.let { it.peerLabel.ifBlank { it.peerDeviceId } }.orEmpty()
        return if (state?.isConnected == true && label.isNotEmpty()) {
            strings.getString(R.string.controller_notification_connected, label)
        } else {
            strings.getString(R.string.controller_notification_text)
        }
    }

    private fun buildNotification(state: ControllerSessionState?): Notification {
        val stopIntent = Intent(this, ControllerForegroundService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPendingIntent = PendingIntent.getService(
            this,
            REQUEST_STOP,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val contentPendingIntent = packageManager.getLaunchIntentForPackage(packageName)?.let {
            PendingIntent.getActivity(
                this,
                REQUEST_OPEN,
                it,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }
        val strings = AppLanguage.contextFor(this)
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(strings.getString(R.string.controller_notification_title))
            .setContentText(notificationText(state))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .apply {
                if (contentPendingIntent != null) {
                    setContentIntent(contentPendingIntent)
                }
            }
            .addAction(
                0,
                strings.getString(R.string.controller_notification_disconnect),
                stopPendingIntent,
            )
            .build()
    }

    private fun ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(NotificationManager::class.java) ?: return
            val strings = AppLanguage.contextFor(this)
            val channel = NotificationChannel(
                CHANNEL_ID,
                strings.getString(R.string.controller_notification_channel_name),
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = strings.getString(R.string.controller_notification_channel_desc)
                setShowBadge(false)
            }
            manager.createNotificationChannel(channel)
        }
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        refreshNotificationLanguage()
    }

    private fun refreshNotificationLanguage() {
        ensureNotificationChannel()
        lastNotificationText = null
        val state = controllerManager()?.state?.value
        if (state != null) {
            updateNotification(state)
        } else if (foregroundStarted) {
            runCatching {
                getSystemService(NotificationManager::class.java)
                    ?.notify(NOTIFICATION_ID, buildNotification(null))
            }
        }
    }

    override fun onDestroy() {
        stopObservingLanguage?.invoke()
        stopObservingLanguage = null
        watcher = null
        watchdog = null
        scope.cancel()
        super.onDestroy()
    }

    companion object {
        private const val TAG = "ControllerForegroundService"
        private const val CHANNEL_ID = "nyadesk_controller_session"
        private const val NOTIFICATION_ID = 4202
        private const val REQUEST_STOP = 1003
        private const val REQUEST_OPEN = 1004
        private const val START_GRACE_MS = 15_000L
        private const val DISCONNECT_TIMEOUT_MS = 5_000L

        const val ACTION_START = "com.nyadesk.android.controller.ACTION_START"
        const val ACTION_STOP = "com.nyadesk.android.controller.ACTION_STOP"

        /** Starts (or refreshes) the keep-alive service while the app is in the foreground. */
        fun start(context: Context) {
            val intent = Intent(context, ControllerForegroundService::class.java).apply {
                action = ACTION_START
            }
            runCatching { ContextCompat.startForegroundService(context, intent) }
                .onFailure { Log.w(TAG, "Unable to start keep-alive service: ${it.message}") }
        }

        /** Tears the service down after an explicit disconnect (safe when not running). */
        fun stop(context: Context) {
            runCatching {
                context.stopService(Intent(context, ControllerForegroundService::class.java))
            }
        }
    }
}
