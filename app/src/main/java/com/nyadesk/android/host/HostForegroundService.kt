package com.nyadesk.android.host

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.content.res.Configuration
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import com.nyadesk.android.AppLanguage
import com.nyadesk.android.R
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * Process-local bridge connecting [HostForegroundService] and [DefaultHostSessionManager].
 */
internal object HostServiceBridge {
    private val _mediaProjection = MutableStateFlow<MediaProjection?>(null)
    val mediaProjection: StateFlow<MediaProjection?> = _mediaProjection.asStateFlow()

    private val _stopEvents = MutableSharedFlow<String>(extraBufferCapacity = 8)
    val stopEvents: SharedFlow<String> = _stopEvents.asSharedFlow()

    fun publishProjection(projection: MediaProjection) {
        _mediaProjection.value = projection
    }

    fun clearProjection(reason: String? = null) {
        _mediaProjection.value = null
        if (reason != null) {
            _stopEvents.tryEmit(reason)
        }
    }
}

/**
 * Android 14+ (API 34+) compliant Foreground Service owning the active [MediaProjection] token.
 *
 * Strictly invokes [ServiceCompat.startForeground] with
 * [ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION] *before* calling
 * [MediaProjectionManager.getMediaProjection], and cleans up cleanly on user stop or
 * system projection revocation ([MediaProjection.Callback.onStop]).
 */
class HostForegroundService : Service() {

    private var mediaProjection: MediaProjection? = null
    private var projectionCallback: MediaProjection.Callback? = null
    private var activeViewerCount: Int = 0
    private var stopObservingLanguage: (() -> Unit)? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        stopObservingLanguage = AppLanguage.observeLegacyChanges(this, ::refreshNotificationLanguage)
        ensureNotificationChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_START -> handleStart(intent)
            ACTION_UPDATE_STATUS -> {
                activeViewerCount = intent.getIntExtra(EXTRA_VIEWER_COUNT, 0).coerceAtLeast(0)
                if (mediaProjection != null) {
                    updateNotification(activeViewerCount)
                }
            }
            ACTION_STOP -> {
                Log.i(TAG, "Stop Sharing requested via action")
                stopProjectionAndSelf("Stopped by user")
            }
            else -> {
                if (mediaProjection == null) {
                    stopSelf(startId)
                }
            }
        }
        return START_NOT_STICKY
    }

    private fun handleStart(intent: Intent) {
        val resultCode = intent.getIntExtra(EXTRA_RESULT_CODE, Activity.RESULT_CANCELED)
        val resultData: Intent? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            intent.getParcelableExtra(EXTRA_RESULT_DATA, Intent::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(EXTRA_RESULT_DATA)
        }

        if (resultCode != Activity.RESULT_OK || resultData == null) {
            Log.w(TAG, "Invalid MediaProjection result (code=$resultCode, data=$resultData)")
            HostServiceBridge.clearProjection("Screen capture permission denied")
            stopSelf()
            return
        }

        // Step 1: Enter foreground with MEDIA_PROJECTION type BEFORE acquiring MediaProjection (API 34+ requirement).
        val notification = buildNotification(activeViewerCount)
        try {
            val fgType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
            } else {
                0
            }
            ServiceCompat.startForeground(this, NOTIFICATION_ID, notification, fgType)
        } catch (e: Exception) {
            Log.e(TAG, "startForeground(MEDIA_PROJECTION) failed: ${e.message}", e)
            HostServiceBridge.clearProjection("Unable to start screen sharing service: ${e.message}")
            stopSelf()
            return
        }

        // Release any stale projection before creating a new one.
        releaseProjectionOnly()

        // Step 2: Acquire MediaProjection only after startForeground() succeeded.
        val projectionManager = getSystemService(MediaProjectionManager::class.java)
        val projection = runCatching {
            projectionManager?.getMediaProjection(resultCode, resultData)
        }.onFailure { e ->
            Log.e(TAG, "getMediaProjection failed: ${e.message}", e)
        }.getOrNull()

        if (projection == null) {
            HostServiceBridge.clearProjection("Failed to acquire MediaProjection")
            stopForegroundCompat()
            stopSelf()
            return
        }

        // Step 3: Register callback immediately (mandatory on Android 14+ before createVirtualDisplay).
        val callback = object : MediaProjection.Callback() {
            override fun onStop() {
                Log.i(TAG, "MediaProjection revoked/stopped by system")
                stopProjectionAndSelf("Screen sharing stopped by system")
            }
        }
        projection.registerCallback(callback, mainHandler)

        mediaProjection = projection
        projectionCallback = callback
        HostServiceBridge.publishProjection(projection)
        Log.i(TAG, "HostForegroundService active with MediaProjection")
    }

    private fun stopProjectionAndSelf(reason: String) {
        releaseProjectionOnly()
        HostServiceBridge.clearProjection(reason)
        stopForegroundCompat()
        stopSelf()
    }

    private fun releaseProjectionOnly() {
        val proj = mediaProjection
        val cb = projectionCallback
        mediaProjection = null
        projectionCallback = null
        if (proj != null) {
            if (cb != null) {
                runCatching { proj.unregisterCallback(cb) }
            }
            runCatching { proj.stop() }
        }
    }

    private fun stopForegroundCompat() {
        runCatching {
            ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        }
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        refreshNotificationLanguage()
    }

    private fun refreshNotificationLanguage() {
        ensureNotificationChannel()
        if (mediaProjection != null) updateNotification(activeViewerCount)
    }

    override fun onDestroy() {
        stopObservingLanguage?.invoke()
        val hadProjection = mediaProjection != null
        releaseProjectionOnly()
        if (hadProjection) {
            HostServiceBridge.clearProjection("Service destroyed")
        }
        super.onDestroy()
    }

    private fun ensureNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val manager = getSystemService(NotificationManager::class.java) ?: return
            val strings = AppLanguage.contextFor(this)
            val channel = NotificationChannel(
                CHANNEL_ID,
                strings.getString(R.string.host_notification_channel_name),
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = strings.getString(R.string.host_notification_channel_desc)
                setShowBadge(false)
            }
            manager.createNotificationChannel(channel)
        }
    }

    private fun updateNotification(viewerCount: Int) {
        val manager = getSystemService(NotificationManager::class.java) ?: return
        manager.notify(NOTIFICATION_ID, buildNotification(viewerCount))
    }

    private fun buildNotification(viewerCount: Int): Notification {
        val stopIntent = Intent(this, HostForegroundService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPendingIntent = PendingIntent.getService(
            this,
            REQUEST_STOP,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val launchIntent = packageManager.getLaunchIntentForPackage(packageName)
        val contentPendingIntent = launchIntent?.let {
            PendingIntent.getActivity(
                this,
                REQUEST_OPEN,
                it,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
        }

        val strings = AppLanguage.contextFor(this)
        val contentText = if (viewerCount > 0) {
            strings.getString(R.string.notification_viewers, viewerCount)
        } else {
            strings.getString(R.string.host_notification_text)
        }

        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(strings.getString(R.string.host_notification_title))
            .setContentText(contentText)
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
                strings.getString(R.string.host_notification_stop),
                stopPendingIntent,
            )
            .build()
    }

    companion object {
        private const val TAG = "HostForegroundService"
        private const val CHANNEL_ID = "nyadesk_host_sharing"
        private const val NOTIFICATION_ID = 4201
        private const val REQUEST_STOP = 1001
        private const val REQUEST_OPEN = 1002

        const val ACTION_START = "com.nyadesk.android.host.ACTION_START"
        const val ACTION_STOP = "com.nyadesk.android.host.ACTION_STOP"
        const val ACTION_UPDATE_STATUS = "com.nyadesk.android.host.ACTION_UPDATE_STATUS"

        const val EXTRA_RESULT_CODE = "result_code"
        const val EXTRA_RESULT_DATA = "result_data"
        const val EXTRA_VIEWER_COUNT = "viewer_count"

        fun start(context: Context, resultCode: Int, data: Intent) {
            val intent = Intent(context, HostForegroundService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_RESULT_CODE, resultCode)
                putExtra(EXTRA_RESULT_DATA, data)
            }
            ContextCompat.startForegroundService(context, intent)
        }

        fun stop(context: Context) {
            val intent = Intent(context, HostForegroundService::class.java).apply {
                action = ACTION_STOP
            }
            runCatching { context.startService(intent) }
                .onFailure { context.stopService(Intent(context, HostForegroundService::class.java)) }
        }

        fun updateViewerCount(context: Context, viewerCount: Int) {
            val intent = Intent(context, HostForegroundService::class.java).apply {
                action = ACTION_UPDATE_STATUS
                putExtra(EXTRA_VIEWER_COUNT, viewerCount)
            }
            runCatching { context.startService(intent) }
        }
    }
}
