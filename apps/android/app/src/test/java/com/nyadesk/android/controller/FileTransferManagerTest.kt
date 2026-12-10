package com.nyadesk.android.controller

import com.nyadesk.android.net.FileTransferListener
import com.nyadesk.android.net.FileTransferTransport
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.InputStream
import java.security.MessageDigest
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class FileTransferManagerTest {

    private val executors = mutableListOf<ExecutorService>()

    @After
    fun tearDown() {
        executors.forEach { it.shutdownNow() }
    }

    private fun newExecutor(): ExecutorService =
        Executors.newSingleThreadExecutor().also { executors += it }

    private class FakeTransport : FileTransferTransport {
        data class Begin(val transferId: String, val name: String, val size: Long, val sha256: String)

        var listener: FileTransferListener? = null
        var beginResult = true
        @Volatile
        var chunkResult = true
        val begins = CopyOnWriteArrayList<Begin>()
        val chunks = CopyOnWriteArrayList<ByteArray>()
        @Volatile
        var ended = false
        @Volatile
        var cancelCalls = 0

        override fun setFileListener(listener: FileTransferListener?) {
            this.listener = listener
        }

        override fun fileSendBegin(
            transferId: String,
            name: String,
            size: Long,
            sha256Hex: String,
        ): Boolean {
            begins += Begin(transferId, name, size, sha256Hex)
            return beginResult
        }

        override fun fileSendChunk(data: ByteArray, length: Int): Boolean {
            if (chunkResult) chunks += data.copyOf(length)
            return chunkResult
        }

        override fun fileSendEnd(): Boolean {
            ended = true
            return true
        }

        override fun fileSendCancel(): Boolean {
            cancelCalls++
            return true
        }

        fun emit(action: String, transferId: String, extraJson: String = "") {
            val payload = """{"transfer_id":"$transferId"$extraJson}""".encodeToByteArray()
            listener?.onFileEvent(7L, action, payload)
        }
    }

    private class MemorySource(
        override val name: String,
        private val data: ByteArray,
    ) : FileSource {
        override val size: Long get() = data.size.toLong()
        override fun openStream(): InputStream = ByteArrayInputStream(data)
    }

    private fun manager(
        transport: FakeTransport,
        clock: () -> Long = { 1_000L },
    ): FileTransferManager = FileTransferManager(
        transport = transport,
        resolver = { error("Uri resolution is not used by these tests") },
        clock = clock,
        executor = newExecutor(),
    )

    private fun collect(
        manager: FileTransferManager,
    ): Pair<CopyOnWriteArrayList<FileTransferState>, CountDownLatch> {
        val states = CopyOnWriteArrayList<FileTransferState>()
        val terminal = CountDownLatch(1)
        manager.setListener { state ->
            states += state
            if (state.phase in TERMINAL_PHASES) terminal.countDown()
        }
        return states to terminal
    }

    private fun awaitUntil(timeoutMs: Long = 3_000, condition: () -> Boolean) {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (System.currentTimeMillis() < deadline) {
            if (condition()) return
            Thread.sleep(10)
        }
        fail("Condition was not met within $timeoutMs ms")
    }

    private fun sha256(data: ByteArray): String =
        MessageDigest.getInstance("SHA-256")
            .digest(data)
            .joinToString("") { "%02x".format(it.toInt() and 0xff) }

    @Test
    fun streamsAcceptedFileAndReportsThrottledProgress() {
        val transport = FakeTransport()
        val fileTransfer = manager(transport)
        val (states, terminal) = collect(fileTransfer)
        val data = ByteArray(300_000) { (it % 251).toByte() }

        assertTrue(fileTransfer.start(MemorySource("报告.txt", data)))
        awaitUntil { transport.begins.size == 1 }

        val begin = transport.begins.single()
        assertEquals("报告.txt", begin.name)
        assertEquals(data.size.toLong(), begin.size)
        assertEquals(sha256(data), begin.sha256)

        transport.emit("file_accept", begin.transferId)
        awaitUntil { transport.ended }
        transport.emit("file_done", begin.transferId, ",\"ok\":true,\"saved_name\":\"报告.txt\"")
        assertTrue(terminal.await(3, TimeUnit.SECONDS))

        assertEquals("success", states.last().phase)
        assertEquals(data.size.toLong(), states.last().sent)
        assertEquals(data.size.toLong(), states.last().total)
        assertEquals("报告.txt", states.last().message)
        assertEquals("preparing", states.first().phase)

        val sent = transport.chunks.fold(ByteArray(0)) { acc, chunk -> acc + chunk }
        assertArrayEquals(data, sent)
        assertTrue(transport.chunks.all { it.size <= 64 * 1024 })
        val sendingStates = states.filter { it.phase == "sending" }
        assertTrue(sendingStates.size in 2..101)
        assertTrue(sendingStates.zipWithNext().all { (a, b) -> b.sent >= a.sent })
        fileTransfer.close()
    }

    @Test
    fun emitsProgressAtMostEveryPercentWithFixedClock() {
        val transport = FakeTransport()
        val fileTransfer = manager(transport)
        val (states, terminal) = collect(fileTransfer)
        val data = ByteArray(1_000_000) { it.toByte() }

        fileTransfer.start(MemorySource("big.bin", data))
        awaitUntil { transport.begins.size == 1 }
        transport.emit("file_accept", transport.begins.single().transferId)
        awaitUntil { transport.ended }
        transport.emit("file_done", transport.begins.single().transferId, ",\"ok\":true")
        assertTrue(terminal.await(3, TimeUnit.SECONDS))

        val sendingStates = states.filter { it.phase == "sending" }
        // 100 percent steps max (plus the initial zero-byte state).
        assertTrue(sendingStates.size <= 101)
        fileTransfer.close()
    }

    @Test
    fun rejectsInvalidSizesWithoutContactingTransport() {
        for (size in listOf(0L, -1L, (2L shl 30) + 1)) {
            val transport = FakeTransport()
            val fileTransfer = manager(transport)
            val (states, terminal) = collect(fileTransfer)
            val source = object : FileSource {
                override val name = "bad.bin"
                override val size = size
                override fun openStream(): InputStream = ByteArrayInputStream(ByteArray(0))
            }

            fileTransfer.start(source)
            assertTrue(terminal.await(3, TimeUnit.SECONDS))
            assertEquals("error", states.last().phase)
            assertTrue(transport.begins.isEmpty())
            assertTrue(transport.chunks.isEmpty())
            fileTransfer.close()
        }
    }

    @Test
    fun reportsRejectionReason() {
        val transport = FakeTransport()
        val fileTransfer = manager(transport)
        val (states, terminal) = collect(fileTransfer)

        fileTransfer.start(MemorySource("a.txt", ByteArray(16)))
        awaitUntil { transport.begins.size == 1 }
        transport.emit("file_reject", transport.begins.single().transferId, ",\"reason\":\"disk full\"")
        assertTrue(terminal.await(3, TimeUnit.SECONDS))

        assertEquals("error", states.last().phase)
        assertEquals("disk full", states.last().message)
        assertTrue(transport.chunks.isEmpty())
        fileTransfer.close()
    }

    @Test
    fun cancelAbortsTransferAndReportsCancelled() {
        val transport = FakeTransport()
        val fileTransfer = manager(transport)
        val (states, terminal) = collect(fileTransfer)

        fileTransfer.start(MemorySource("a.txt", ByteArray(64)))
        awaitUntil { transport.begins.size == 1 }
        fileTransfer.cancel()
        assertTrue(terminal.await(3, TimeUnit.SECONDS))

        assertEquals("cancelled", states.last().phase)
        assertEquals(1, transport.cancelCalls)
        transport.emit("file_accept", transport.begins.single().transferId)
        Thread.sleep(250)
        assertEquals(1, states.count { it.phase in TERMINAL_PHASES })
        fileTransfer.close()
    }

    @Test
    fun sessionEndCleansUpSilentlyAndAllowsNewTransfer() {
        val transport = FakeTransport()
        val fileTransfer = manager(transport)
        val (states, _) = collect(fileTransfer)

        fileTransfer.start(MemorySource("a.txt", ByteArray(64)))
        awaitUntil { transport.begins.size == 1 }
        fileTransfer.onSessionEnded()
        Thread.sleep(300)
        assertTrue(states.none { it.phase in TERMINAL_PHASES })

        assertTrue(fileTransfer.start(MemorySource("b.txt", ByteArray(32))))
        awaitUntil { transport.begins.size == 2 }
        assertEquals("b.txt", transport.begins.last().name)
        fileTransfer.close()
    }

    @Test
    fun rejectsConcurrentTransfers() {
        val transport = FakeTransport()
        val fileTransfer = manager(transport)
        val (states, _) = collect(fileTransfer)

        assertTrue(fileTransfer.start(MemorySource("a.txt", ByteArray(16))))
        awaitUntil { transport.begins.size == 1 }
        assertFalse(fileTransfer.start(MemorySource("b.txt", ByteArray(16))))
        assertEquals("error", states.last().phase)
        assertEquals(1, transport.begins.size)
        fileTransfer.close()
    }

    private companion object {
        val TERMINAL_PHASES = setOf("success", "error", "cancelled")
    }
}
