package com.nyadesk.android.controller

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import android.util.Log
import com.nyadesk.android.net.FileTransferListener
import com.nyadesk.android.net.FileTransferTransport
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest
import java.util.UUID
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/** UI-facing snapshot of the single active controller-side file transfer. */
data class FileTransferState(
    val phase: String,
    val sent: Long,
    val total: Long,
    val message: String? = null,
)

/** Injectable file reading seam so the transfer state machine is JVM-testable. */
internal interface FileSource {
    val name: String
    val size: Long
    fun openStream(): InputStream
}

/**
 * Sends one local file to the currently connected host (protocol.md §2.6).
 *
 * Hashing, streaming and waiting for control messages all happen on a dedicated
 * worker thread; [FileTransferListener] callbacks fire on that thread and must
 * hand off to the main thread themselves.
 */
class FileTransferManager internal constructor(
    private val transport: FileTransferTransport,
    private val resolver: (Uri) -> FileSource,
    private val clock: () -> Long,
    private val executor: ExecutorService,
) : FileTransferListener {

    /** Production constructor used by [DefaultControllerSessionManager]. */
    constructor(context: Context, transport: FileTransferTransport) : this(
        transport = transport,
        resolver = { uri -> resolveContentSource(context.contentResolver, uri) },
        clock = System::currentTimeMillis,
        executor = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "nyadesk-file-send").apply { isDaemon = true }
        },
    )

    private val lock = Any()
    private var active: Transfer? = null

    @Volatile
    private var listener: ((FileTransferState) -> Unit)? = null

    @Volatile
    private var closed = false

    init {
        transport.setFileListener(this)
    }

    fun setListener(listener: ((FileTransferState) -> Unit)?) {
        this.listener = listener
    }

    /** Resolves and sends [uri]; progress and failures arrive through the listener. */
    fun send(uri: Uri) {
        if (closed) return
        val transfer = beginTransfer() ?: return
        val scheduled = execute {
            val source = try {
                resolver(uri)
            } catch (error: Exception) {
                Log.w(TAG, "Failed to resolve file source: ${error.message}")
                null
            }
            if (source == null) {
                fail(transfer, "Unable to read the selected file")
                return@execute
            }
            transfer.source = source
            runTransfer(transfer)
        }
        if (!scheduled) fail(transfer, "The file transfer worker is unavailable")
    }

    /** Test seam bypassing Uri resolution; returns false when another transfer is active. */
    internal fun start(source: FileSource): Boolean {
        if (closed) return false
        val transfer = beginTransfer() ?: return false
        transfer.source = source
        if (!execute { runTransfer(transfer) }) {
            fail(transfer, "The file transfer worker is unavailable")
            return false
        }
        return true
    }

    fun cancel() {
        val transfer = synchronized(lock) { active } ?: return
        if (!transfer.cancelled.compareAndSet(false, true)) return
        transfer.wake()
        transport.fileSendCancel()
        finish(transfer, FileTransferState(PHASE_CANCELLED, transfer.lastSent.get(), transfer.total))
    }

    /** Drops the active transfer without reporting anything (session ended). */
    fun onSessionEnded() {
        val transfer = synchronized(lock) {
            val current = active
            active = null
            current
        } ?: return
        transfer.cancelled.set(true)
        transfer.wake()
    }

    fun close() {
        closed = true
        listener = null
        onSessionEnded()
        runCatching { transport.setFileListener(null) }
        executor.shutdownNow()
    }

    override fun onFileEvent(sessionId: Long, action: String, payloadJson: ByteArray) {
        if (!action.startsWith("file_")) return
        val payload = runCatching { payloadJson.decodeToString() }.getOrNull() ?: return
        val transferId = payloadField(payload, "transfer_id") ?: return
        val transfer = synchronized(lock) {
            active?.takeIf { it.transferId == transferId }
        } ?: return
        transfer.events.offer(FileEvent(action, payload))
    }

    private fun beginTransfer(): Transfer? {
        var busy = false
        val transfer = synchronized(lock) {
            if (active != null) {
                busy = true
                null
            } else {
                Transfer(UUID.randomUUID().toString()).also { active = it }
            }
        }
        if (busy) {
            emit(FileTransferState(PHASE_ERROR, 0, 0, BUSY_MESSAGE))
        }
        return transfer
    }

    private fun execute(block: () -> Unit): Boolean = try {
        executor.execute(block)
        true
    } catch (error: Exception) {
        Log.w(TAG, "File transfer worker unavailable: ${error.message}")
        false
    }

    private fun runTransfer(transfer: Transfer) {
        val source = transfer.source ?: return
        transfer.total = source.size.coerceAtLeast(0)
        val invalid = validate(source)
        if (invalid != null) {
            fail(transfer, invalid)
            return
        }
        try {
            emit(FileTransferState(PHASE_PREPARING, 0, source.size))
            val sha256 = hashFile(transfer, source) ?: return finishCancelled(transfer)
            if (transfer.cancelled.get()) return finishCancelled(transfer)
            if (!transport.fileSendBegin(
                    transfer.transferId,
                    sanitizeFileName(source.name),
                    source.size,
                    sha256,
                )
            ) {
                fail(transfer, "The remote session rejected the file transfer")
                return
            }

            val accepted = await(transfer, ACCEPT_ACTIONS) ?: return finishCancelled(transfer)
            when (accepted.action) {
                "file_accept" -> Unit
                "file_reject" -> return fail(
                    transfer,
                    payloadField(accepted.payload, "reason") ?: "The remote device rejected the file",
                )
                else -> return finishCancelled(transfer)
            }

            emit(FileTransferState(PHASE_SENDING, 0, source.size))
            if (!streamFile(transfer, source)) {
                if (!transfer.cancelled.get()) fail(transfer, "Sending the file failed")
                return
            }
            if (!transport.fileSendEnd()) {
                fail(transfer, "Could not finish the file transfer")
                return
            }

            val done = await(transfer, DONE_ACTIONS) ?: return finishCancelled(transfer)
            when (done.action) {
                "file_done" -> {
                    if (payloadField(done.payload, "ok")?.toBooleanStrictOrNull() == false) {
                        fail(transfer, "The remote device could not save the file")
                    } else {
                        finish(
                            transfer,
                            FileTransferState(
                                PHASE_SUCCESS,
                                source.size,
                                source.size,
                                payloadField(done.payload, "saved_name"),
                            ),
                        )
                    }
                }
                "file_reject" -> fail(
                    transfer,
                    payloadField(done.payload, "reason") ?: "The remote device rejected the file",
                )
                else -> finishCancelled(transfer)
            }
        } catch (error: InterruptedException) {
            finishCancelled(transfer)
        } catch (error: Exception) {
            if (transfer.cancelled.get()) {
                finishCancelled(transfer)
            } else {
                Log.w(TAG, "File transfer failed: ${error.message}")
                fail(transfer, error.message ?: "File transfer failed")
            }
        }
    }

    private fun hashFile(transfer: Transfer, source: FileSource): String? {
        val digest = MessageDigest.getInstance("SHA-256")
        openStream(transfer, source).use { input ->
            val buffer = ByteArray(HASH_BUFFER_SIZE)
            while (true) {
                if (transfer.cancelled.get()) return null
                val read = input.read(buffer)
                if (read < 0) break
                if (read > 0) digest.update(buffer, 0, read)
            }
        }
        return digest.digest().joinToString("") { "%02x".format(it.toInt() and 0xff) }
    }

    private fun streamFile(transfer: Transfer, source: FileSource): Boolean {
        var sent = 0L
        var lastEmitAt = 0L
        var lastPercent = -1
        openStream(transfer, source).use { input ->
            val buffer = ByteArray(CHUNK_SIZE)
            while (true) {
                if (transfer.cancelled.get()) return false
                val read = input.read(buffer)
                if (read < 0) break
                if (read == 0) continue
                if (!transport.fileSendChunk(buffer, read)) {
                    if (transfer.cancelled.get()) return false
                    Log.w(TAG, "Native file chunk rejected at $sent/${source.size}")
                    return false
                }
                sent += read
                transfer.lastSent.set(sent)
                val now = clock()
                val percent = (sent * 100 / source.size).toInt()
                if (percent != lastPercent || now - lastEmitAt >= PROGRESS_INTERVAL_MS) {
                    lastEmitAt = now
                    lastPercent = percent
                    emit(FileTransferState(PHASE_SENDING, sent, source.size))
                }
            }
        }
        return true
    }

    private fun openStream(transfer: Transfer, source: FileSource): InputStream {
        val input = source.openStream()
        transfer.stream = input
        return input
    }

    private fun await(transfer: Transfer, terminal: Set<String>): FileEvent? {
        while (true) {
            if (transfer.cancelled.get()) return null
            val event = try {
                transfer.events.poll(POLL_INTERVAL_MS, TimeUnit.MILLISECONDS)
            } catch (error: InterruptedException) {
                return null
            } ?: continue
            if (event.action in terminal) return event
        }
    }

    private fun finish(transfer: Transfer, state: FileTransferState) {
        val owned = synchronized(lock) {
            if (active !== transfer) return
            active = null
            true
        }
        transfer.stream?.let { runCatching { it.close() } }
        transfer.stream = null
        if (owned) emit(state)
    }

    private fun fail(transfer: Transfer, message: String) {
        finish(transfer, FileTransferState(PHASE_ERROR, transfer.lastSent.get(), transfer.total, message))
    }

    private fun finishCancelled(transfer: Transfer) {
        finish(transfer, FileTransferState(PHASE_CANCELLED, transfer.lastSent.get(), transfer.total))
    }

    private fun emit(state: FileTransferState) {
        val sink = listener ?: return
        runCatching { sink(state) }
            .onFailure { Log.w(TAG, "File transfer listener failed: ${it.message}") }
    }

    private fun validate(source: FileSource): String? = when {
        source.size <= 0L -> "The selected file is empty or its size is unknown"
        source.size > MAX_FILE_SIZE -> "Files larger than 2 GiB cannot be sent"
        else -> null
    }

    private inner class Transfer(val transferId: String) {
        @Volatile
        var source: FileSource? = null

        @Volatile
        var total: Long = 0

        @Volatile
        var stream: InputStream? = null

        val cancelled = AtomicBoolean(false)
        val lastSent = AtomicLong(0)
        val events = LinkedBlockingQueue<FileEvent>(EVENT_QUEUE_CAPACITY)

        fun wake() {
            runCatching { stream?.close() }
            events.offer(WAKE_EVENT)
        }
    }

    private data class FileEvent(val action: String, val payload: String)

    companion object {
        private const val TAG = "FileTransferManager"
        private const val CHUNK_SIZE = 64 * 1024
        private const val HASH_BUFFER_SIZE = 8 * 1024
        private const val MAX_FILE_SIZE = 2L shl 30
        private const val MAX_NAME_BYTES = 255
        private const val PROGRESS_INTERVAL_MS = 200L
        private const val POLL_INTERVAL_MS = 200L
        private const val EVENT_QUEUE_CAPACITY = 16
        private const val BUSY_MESSAGE = "Another file transfer is already in progress"

        private const val PHASE_PREPARING = "preparing"
        private const val PHASE_SENDING = "sending"
        private const val PHASE_SUCCESS = "success"
        private const val PHASE_ERROR = "error"
        private const val PHASE_CANCELLED = "cancelled"

        private val ACCEPT_ACTIONS = setOf("file_accept", "file_reject", "file_cancel")
        private val DONE_ACTIONS = setOf("file_done", "file_reject", "file_cancel")
        private val WAKE_EVENT = FileEvent("wake", "{}")

        private val JSON = Json { ignoreUnknownKeys = true }

        private fun payloadField(payload: String, key: String): String? = runCatching {
            val element = JSON.parseToJsonElement(payload).jsonObject[key]
            element?.jsonPrimitive?.let { it.booleanOrNull?.toString() ?: it.content }
        }.getOrNull()

        private fun sanitizeFileName(raw: String): String {
            val name = raw.trim().ifEmpty { "file" }
            if (name.encodeToByteArray().size <= MAX_NAME_BYTES) return name
            val out = StringBuilder()
            var bytes = 0
            var index = 0
            while (index < name.length) {
                val codePoint = name.codePointAt(index)
                val chunk = String(Character.toChars(codePoint))
                val size = chunk.encodeToByteArray().size
                if (bytes + size > MAX_NAME_BYTES) break
                out.append(chunk)
                bytes += size
                index += Character.charCount(codePoint)
            }
            return out.toString().ifEmpty { "file" }
        }
    }
}

private class ContentFileSource(
    private val resolver: ContentResolver,
    private val uri: Uri,
    override val name: String,
    override val size: Long,
) : FileSource {
    override fun openStream(): InputStream =
        resolver.openInputStream(uri) ?: throw IOException("Unable to open the selected file")
}

internal fun resolveContentSource(resolver: ContentResolver, uri: Uri): FileSource {
    var displayName: String? = null
    runCatching {
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (index >= 0) displayName = cursor.getString(index)
            }
        }
    }
    val name = displayName?.takeIf { it.isNotBlank() }
        ?: uri.lastPathSegment?.substringAfterLast('/')?.takeIf { it.isNotBlank() }
        ?: "file"
    val size = runCatching {
        resolver.openFileDescriptor(uri, "r")?.use { it.statSize } ?: -1L
    }.getOrDefault(-1L)
    return ContentFileSource(resolver, uri, name, size)
}
