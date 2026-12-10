package com.nyadesk.android.controller

import android.app.Activity
import android.app.Application
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import java.security.MessageDigest
import java.util.concurrent.atomic.AtomicInteger

/**
 * Narrow seam over the platform clipboard; keeps sync policy unit-testable off-device.
 */
internal interface ClipboardPlatform {
    fun start(onLocalChange: () -> Unit)
    fun stop()
    fun isForeground(): Boolean
    fun readText(): String?
    fun writeText(text: String)
    fun close()
}

/**
 * Controller-facing seam consumed by [DefaultControllerSessionManager].
 */
internal interface ClipboardSyncPort {
    fun setEnabled(enabled: Boolean)
    fun setSessionActive(active: Boolean)
    fun onRemoteClipboard(text: String)
    fun close()
}

/**
 * Mirrors text between the Android clipboard and the remote host over the existing
 * `session.control` actions (`clipboard` / `clipboard_sync`).
 *
 * Local changes are published only while sync is enabled, the session holds control
 * permission, and an app activity is started. Android 10+ silently returns an empty
 * clipboard to background apps, so the foreground gate avoids both failed reads and
 * leaking the clipboard to a background process. Content hashes suppress echoes in
 * both directions and outbound text is capped at [MAX_CLIPBOARD_TEXT_BYTES] so the
 * JSON-wrapped QUIC control frame stays under its 64 KiB limit.
 */
internal class ClipboardSyncManager internal constructor(
    private val platform: ClipboardPlatform,
    private val isSyncAllowed: () -> Boolean,
    private val publish: (String) -> Boolean,
) : ClipboardSyncPort {

    /**
     * Production constructor. [isSyncAllowed] is evaluated on every local clipboard
     * change and should report `clipboardSyncEnabled && canControl`.
     */
    constructor(
        context: Context,
        isSyncAllowed: () -> Boolean,
        publish: (String) -> Boolean,
    ) : this(
        platform = AndroidClipboardPlatform(context),
        isSyncAllowed = isSyncAllowed,
        publish = publish,
    )

    @Volatile
    private var enabled = false

    @Volatile
    private var sessionActive = false

    @Volatile
    private var lastLocalHash: String? = null

    @Volatile
    private var lastPublishedHash: String? = null

    // Back-to-back remote writes can produce clipboard callbacks out of order; keep a
    // small window of applied hashes and consume each one as its callback arrives.
    private val echoLock = Any()
    private val pendingRemoteHashes = ArrayDeque<String>()

    private val localChangeListener: () -> Unit = { handleLocalClipboardChanged() }

    override fun setEnabled(enabled: Boolean) {
        if (this.enabled == enabled) return
        this.enabled = enabled
        if (!enabled) clearHashes()
        updateRegistration()
    }

    override fun setSessionActive(active: Boolean) {
        if (sessionActive == active) return
        sessionActive = active
        if (!active) clearHashes()
        updateRegistration()
    }

    override fun onRemoteClipboard(text: String) {
        if (!enabled || !sessionActive || text.isEmpty()) return
        val hash = contentHash(text)
        // Echo of text this device published, or a duplicate delivery.
        if (hash == lastPublishedHash || hash == lastLocalHash) return
        if (!rememberRemoteWrite(hash)) return
        // Track the applied text so a later user copy of older content is not
        // mistaken for a duplicate of what was published before this write.
        lastLocalHash = hash
        platform.writeText(text)
    }

    private fun handleLocalClipboardChanged() {
        if (!enabled || !sessionActive || !isSyncAllowed() || !platform.isForeground()) return
        val text = platform.readText()
        if (text.isNullOrEmpty()) return
        val hash = contentHash(text)
        if (consumeRemoteEcho(hash)) {
            // Our own write from a remote clipboard event; do not mirror it back.
            return
        }
        if (hash == lastLocalHash) return
        val payload = truncateUtf8(text)
        if (payload.isEmpty()) return
        lastLocalHash = hash
        if (publish(payload)) {
            lastPublishedHash = contentHash(payload)
        }
    }

    private fun rememberRemoteWrite(hash: String): Boolean = synchronized(echoLock) {
        if (hash in pendingRemoteHashes) return@synchronized false
        pendingRemoteHashes.addLast(hash)
        while (pendingRemoteHashes.size > MAX_PENDING_REMOTE_HASHES) {
            pendingRemoteHashes.removeFirst()
        }
        true
    }

    private fun consumeRemoteEcho(hash: String): Boolean = synchronized(echoLock) {
        pendingRemoteHashes.remove(hash)
    }

    @Synchronized
    private fun updateRegistration() {
        if (enabled && sessionActive) {
            platform.start(localChangeListener)
        } else {
            platform.stop()
        }
    }

    private fun clearHashes() {
        lastLocalHash = null
        lastPublishedHash = null
        synchronized(echoLock) { pendingRemoteHashes.clear() }
    }

    override fun close() {
        enabled = false
        sessionActive = false
        clearHashes()
        platform.close()
    }

    companion object {
        /** 48 KiB leaves headroom inside the 64 KiB control-frame budget. */
        const val MAX_CLIPBOARD_TEXT_BYTES: Int = 48 * 1024

        private const val MAX_PENDING_REMOTE_HASHES = 8
        private const val CLIP_LABEL = "NyaDesk"

        /**
         * Truncates [text] to at most [maxBytes] UTF-8 bytes without splitting a
         * multi-byte code point.
         */
        internal fun truncateUtf8(text: String, maxBytes: Int = MAX_CLIPBOARD_TEXT_BYTES): String {
            if (maxBytes <= 0) return ""
            val bytes = text.toByteArray(Charsets.UTF_8)
            if (bytes.size <= maxBytes) return text
            var end = maxBytes
            // Backtrack over UTF-8 continuation bytes (10xxxxxx) to the start of the
            // code point that would cross the limit.
            while (end > 0 && (bytes[end].toInt() and 0xC0) == 0x80) {
                end--
            }
            return String(bytes, 0, end, Charsets.UTF_8)
        }

        internal fun contentHash(text: String): String {
            val digest = MessageDigest.getInstance("SHA-256")
                .digest(text.toByteArray(Charsets.UTF_8))
            return digest.joinToString("") { "%02x".format(it.toInt() and 0xFF) }
        }
    }
}

/**
 * Android clipboard access plus process-wide foreground tracking via
 * [Application.ActivityLifecycleCallbacks] (no extra lifecycle-process dependency).
 */
internal class AndroidClipboardPlatform(context: Context) : ClipboardPlatform {
    private val appContext: Context = context.applicationContext
    private val clipboard =
        appContext.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    private val mainHandler = Handler(Looper.getMainLooper())
    private val startedActivities = AtomicInteger(0)

    @Volatile
    private var onChange: (() -> Unit)? = null

    @Volatile
    private var listenerRegistered = false

    @Volatile
    private var callbacksRegistered = false

    private val clipListener = object : ClipboardManager.OnPrimaryClipChangedListener {
        override fun onPrimaryClipChanged() {
            onChange?.invoke()
        }
    }

    private val lifecycleCallbacks = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityStarted(activity: Activity) {
            startedActivities.incrementAndGet()
        }

        override fun onActivityStopped(activity: Activity) {
            if (startedActivities.get() > 0) startedActivities.decrementAndGet()
        }

        override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {}
        override fun onActivityResumed(activity: Activity) {}
        override fun onActivityPaused(activity: Activity) {}
        override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) {}
        override fun onActivityDestroyed(activity: Activity) {}
    }

    init {
        // AppContainer builds this from Application.onCreate, before any activity
        // starts, so the started/stopped counter sees the whole process lifetime.
        runOnMain { registerLifecycleCallbacks() }
    }

    override fun start(onLocalChange: () -> Unit) = runOnMain {
        onChange = onLocalChange
        registerLifecycleCallbacks()
        if (!listenerRegistered) {
            clipboard.addPrimaryClipChangedListener(clipListener)
            listenerRegistered = true
        }
    }

    override fun stop() = runOnMain {
        onChange = null
        if (listenerRegistered) {
            clipboard.removePrimaryClipChangedListener(clipListener)
            listenerRegistered = false
        }
    }

    override fun isForeground(): Boolean = startedActivities.get() > 0

    override fun readText(): String? = runCatching {
        val clip = clipboard.primaryClip ?: return@runCatching null
        if (clip.itemCount == 0) return@runCatching null
        clip.getItemAt(0)?.coerceToText(appContext)?.toString()?.takeIf { it.isNotEmpty() }
    }.getOrNull()

    override fun writeText(text: String) = runOnMain {
        runCatching { clipboard.setPrimaryClip(ClipData.newPlainText(CLIP_LABEL, text)) }
            .onFailure { Log.w(TAG, "Unable to write remote clipboard: ${it.message}") }
    }

    override fun close() = runOnMain {
        stop()
        if (callbacksRegistered) {
            (appContext as? Application)?.unregisterActivityLifecycleCallbacks(lifecycleCallbacks)
            callbacksRegistered = false
        }
    }

    private fun registerLifecycleCallbacks() {
        if (callbacksRegistered) return
        (appContext as? Application)?.registerActivityLifecycleCallbacks(lifecycleCallbacks)
        callbacksRegistered = true
    }

    private fun runOnMain(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post(block)
        }
    }

    companion object {
        private const val TAG = "ClipboardSyncManager"
        private const val CLIP_LABEL = "NyaDesk"
    }
}
