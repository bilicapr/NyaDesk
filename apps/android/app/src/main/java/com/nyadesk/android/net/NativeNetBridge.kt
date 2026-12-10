package com.nyadesk.android.net

import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Callback interface invoked from C/JNI (`nyadesk_jni.c`) on Go dispatcher goroutines.
 * All JSON payloads are passed as raw UTF-8 byte arrays to avoid JNI Modified-UTF-8
 * issues with supplementary Unicode / emoji characters.
 */
internal interface NativeNetCallback {
    fun onNativeEvent(role: String, event: String, dataJsonUtf8: ByteArray)
    fun onNativeVideoFrame(rawFrame: ByteArray)
    fun onNativeInputEvent(inputJsonUtf8: ByteArray)
}

/** Receives decoded controller audio frames (s16le interleaved) on a Go thread. */
internal interface NativeAudioCallback {
    fun onNativeAudio(pcm: ByteArray, sampleRate: Int, channels: Int)
}

/** Receives protocol.md §2.6 file transfer control messages on a Go thread. */
internal interface NativeFileCallback {
    fun onNativeFileEvent(sessionId: Long, action: String, payloadJsonUtf8: ByteArray)
}

/**
 * Abstraction over JNI calls so [GoNetTransport] is fully unit-testable on the JVM.
 */
internal interface NativeBackend {
    fun start(configJsonUtf8: ByteArray, callback: NativeNetCallback): Long
    fun stop(ctxPtr: Long)
    fun call(ctxPtr: Long, role: String, method: String, paramsJsonUtf8: ByteArray): ByteArray?
    fun sendVideoFrame(ctxPtr: Long, packet: ByteArray, offset: Int, length: Int): Boolean
    fun sendVideoFrameDirect(ctxPtr: Long, buffer: ByteBuffer, offset: Int, length: Int): Boolean
    fun sendInput(ctxPtr: Long, inputJsonUtf8: ByteArray): Boolean
    fun notifyNetworkChanged(ctxPtr: Long)
    fun setRoleActive(ctxPtr: Long, role: String, active: Boolean)
    fun notifyVideoDropped(ctxPtr: Long, header: ByteArray)
    fun setAudioCallback(ctxPtr: Long, callback: NativeAudioCallback?)
    fun setFileCallback(ctxPtr: Long, callback: NativeFileCallback?)
    fun fileSendBegin(
        ctxPtr: Long,
        transferId: String,
        name: String,
        size: Long,
        sha256Hex: String,
    ): Boolean
    fun fileSendChunk(ctxPtr: Long, data: ByteArray, length: Int): Boolean
    fun fileSendEnd(ctxPtr: Long): Boolean
    fun fileSendCancel(ctxPtr: Long): Boolean
}

/**
 * JNI bridge binding Kotlin to `libnyadesk_jni.so` -> `libnyadesk_net.so` (Go).
 */
internal object NativeNetBridge : NativeBackend {
    private val librariesLoaded = AtomicBoolean(false)

    private fun ensureLoaded() {
        if (librariesLoaded.get()) return
        synchronized(this) {
            if (librariesLoaded.get()) return
            // Preload Go shared library if present so dlopen fallback also finds it.
            runCatching { System.loadLibrary("nyadesk_net") }
            System.loadLibrary("nyadesk_jni")
            librariesLoaded.set(true)
        }
    }

    override fun start(configJsonUtf8: ByteArray, callback: NativeNetCallback): Long {
        ensureLoaded()
        return nativeStart(configJsonUtf8, callback)
    }

    override fun stop(ctxPtr: Long) {
        if (!librariesLoaded.get() || ctxPtr == 0L) return
        nativeStop(ctxPtr)
    }

    override fun call(
        ctxPtr: Long,
        role: String,
        method: String,
        paramsJsonUtf8: ByteArray,
    ): ByteArray? {
        if (!librariesLoaded.get() || ctxPtr == 0L) return null
        return nativeCall(ctxPtr, role, method, paramsJsonUtf8)
    }

    override fun sendVideoFrame(
        ctxPtr: Long,
        packet: ByteArray,
        offset: Int,
        length: Int,
    ): Boolean {
        if (!librariesLoaded.get() || ctxPtr == 0L) return false
        return nativeSendVideoFrame(ctxPtr, packet, offset, length)
    }

    override fun sendVideoFrameDirect(
        ctxPtr: Long,
        buffer: ByteBuffer,
        offset: Int,
        length: Int,
    ): Boolean {
        if (!librariesLoaded.get() || ctxPtr == 0L) return false
        return nativeSendVideoFrameDirect(ctxPtr, buffer, offset, length)
    }

    override fun sendInput(ctxPtr: Long, inputJsonUtf8: ByteArray): Boolean {
        if (!librariesLoaded.get() || ctxPtr == 0L) return false
        return nativeSendInput(ctxPtr, inputJsonUtf8)
    }

    override fun notifyNetworkChanged(ctxPtr: Long) {
        if (!librariesLoaded.get() || ctxPtr == 0L) return
        nativeNotifyNetworkChanged(ctxPtr)
    }

    override fun setRoleActive(ctxPtr: Long, role: String, active: Boolean) {
        if (!librariesLoaded.get() || ctxPtr == 0L) return
        nativeSetRoleActive(ctxPtr, role, active)
    }

    override fun notifyVideoDropped(ctxPtr: Long, header: ByteArray) {
        if (!librariesLoaded.get() || ctxPtr == 0L) return
        nativeNotifyVideoDropped(ctxPtr, header)
    }

    override fun setAudioCallback(ctxPtr: Long, callback: NativeAudioCallback?) {
        if (!librariesLoaded.get() || ctxPtr == 0L) return
        nativeSetAudioCallback(ctxPtr, callback)
    }

    override fun setFileCallback(ctxPtr: Long, callback: NativeFileCallback?) {
        if (!librariesLoaded.get() || ctxPtr == 0L) return
        nativeSetFileCallback(ctxPtr, callback)
    }

    override fun fileSendBegin(
        ctxPtr: Long,
        transferId: String,
        name: String,
        size: Long,
        sha256Hex: String,
    ): Boolean {
        if (!librariesLoaded.get() || ctxPtr == 0L) return false
        // Strings cross JNI as explicit UTF-8 bytes: GetStringUTFChars uses
        // Modified UTF-8, which breaks names containing supplementary characters.
        return nativeFileSendBegin(
            ctxPtr,
            transferId.encodeToByteArray(),
            name.encodeToByteArray(),
            size,
            sha256Hex.encodeToByteArray(),
        )
    }

    override fun fileSendChunk(ctxPtr: Long, data: ByteArray, length: Int): Boolean {
        if (!librariesLoaded.get() || ctxPtr == 0L) return false
        return nativeFileSendChunk(ctxPtr, data, length)
    }

    override fun fileSendEnd(ctxPtr: Long): Boolean {
        if (!librariesLoaded.get() || ctxPtr == 0L) return false
        return nativeFileSendEnd(ctxPtr)
    }

    override fun fileSendCancel(ctxPtr: Long): Boolean {
        if (!librariesLoaded.get() || ctxPtr == 0L) return false
        return nativeFileSendCancel(ctxPtr)
    }

    private external fun nativeStart(
        configJsonBytes: ByteArray,
        callbackObj: NativeNetCallback,
    ): Long

    private external fun nativeStop(ctxPtr: Long)

    private external fun nativeCall(
        ctxPtr: Long,
        role: String,
        method: String,
        paramsJsonBytes: ByteArray,
    ): ByteArray?

    private external fun nativeSendVideoFrame(
        ctxPtr: Long,
        packet: ByteArray,
        offset: Int,
        length: Int,
    ): Boolean

    private external fun nativeSendVideoFrameDirect(
        ctxPtr: Long,
        directBuffer: ByteBuffer,
        offset: Int,
        length: Int,
    ): Boolean

    private external fun nativeSendInput(
        ctxPtr: Long,
        inputJsonBytes: ByteArray,
    ): Boolean

    private external fun nativeNotifyNetworkChanged(ctxPtr: Long)

    private external fun nativeSetRoleActive(
        ctxPtr: Long,
        role: String,
        active: Boolean,
    )

    private external fun nativeNotifyVideoDropped(
        ctxPtr: Long,
        header: ByteArray,
    )

    private external fun nativeSetAudioCallback(
        ctxPtr: Long,
        callbackObj: NativeAudioCallback?,
    )

    private external fun nativeSetFileCallback(
        ctxPtr: Long,
        callbackObj: NativeFileCallback?,
    )

    private external fun nativeFileSendBegin(
        ctxPtr: Long,
        transferIdUtf8: ByteArray,
        nameUtf8: ByteArray,
        size: Long,
        sha256HexUtf8: ByteArray,
    ): Boolean

    private external fun nativeFileSendChunk(
        ctxPtr: Long,
        data: ByteArray,
        length: Int,
    ): Boolean

    private external fun nativeFileSendEnd(ctxPtr: Long): Boolean

    private external fun nativeFileSendCancel(ctxPtr: Long): Boolean
}
