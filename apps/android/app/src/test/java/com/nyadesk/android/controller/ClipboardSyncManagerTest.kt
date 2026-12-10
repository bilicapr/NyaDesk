package com.nyadesk.android.controller

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ClipboardSyncManagerTest {

    private class FakeClipboardPlatform : ClipboardPlatform {
        var foreground = true
        var text: String? = null
        var readCount = 0
        var startCount = 0
        var stopCount = 0
        var closed = false
        val written = mutableListOf<String>()
        private var listener: (() -> Unit)? = null

        override fun start(onLocalChange: () -> Unit) {
            listener = onLocalChange
            startCount++
        }

        override fun stop() {
            listener = null
            stopCount++
        }

        override fun isForeground(): Boolean = foreground

        override fun readText(): String? {
            readCount++
            return text
        }

        override fun writeText(text: String) {
            written += text
            this.text = text
        }

        override fun close() {
            listener = null
            closed = true
        }

        fun copy(newText: String?) {
            text = newText
            listener?.invoke()
        }
    }

    private class Harness {
        val platform = FakeClipboardPlatform()
        var syncAllowed = true
        val published = mutableListOf<String>()
        val manager = ClipboardSyncManager(
            platform = platform,
            isSyncAllowed = { syncAllowed },
            publish = { text ->
                published += text
                true
            },
        )

        init {
            manager.setEnabled(true)
            manager.setSessionActive(true)
        }
    }

    @Test
    fun localChangePublishesOnlyNewContent() {
        val h = Harness()
        h.platform.copy("hello")
        assertEquals(listOf("hello"), h.published)

        h.platform.copy("hello")
        assertEquals(1, h.published.size)

        h.platform.copy("world")
        assertEquals(listOf("hello", "world"), h.published)
    }

    @Test
    fun permissionAndForegroundGateReadsAndPublishing() {
        val h = Harness()
        h.syncAllowed = false
        h.platform.copy("view-only")
        assertTrue(h.published.isEmpty())
        // Permission is checked before touching the clipboard at all.
        assertEquals(0, h.platform.readCount)

        h.syncAllowed = true
        h.platform.foreground = false
        h.platform.copy("background")
        assertTrue(h.published.isEmpty())
        // Android 10+ blocks background reads, so the listener must not attempt one.
        assertEquals(0, h.platform.readCount)

        h.platform.foreground = true
        h.platform.copy("foreground")
        assertEquals(listOf("foreground"), h.published)
    }

    @Test
    fun disablingOrEndingSessionStopsListeningAndClearsHashes() {
        val h = Harness()
        h.platform.copy("one")
        assertEquals(1, h.published.size)

        h.manager.setSessionActive(false)
        h.platform.copy("two")
        assertEquals(1, h.published.size)

        h.manager.setSessionActive(true)
        h.platform.copy("one")
        // Hash state was cleared with the session, so the same text syncs again.
        assertEquals(listOf("one", "one"), h.published)

        h.manager.setEnabled(false)
        h.platform.copy("three")
        assertEquals(2, h.published.size)
    }

    @Test
    fun remoteClipboardWritesOnceWithoutEchoingBack() {
        val h = Harness()
        h.manager.onRemoteClipboard("from host")
        assertEquals(listOf("from host"), h.platform.written)

        h.platform.copy("from host") // listener fires for our own write
        assertTrue(h.published.isEmpty())

        h.platform.copy("local text") // a genuine later change still syncs
        assertEquals(listOf("local text"), h.published)

        h.manager.onRemoteClipboard("local text") // echo of the local publish
        assertEquals(1, h.platform.written.size)
    }

    @Test
    fun remoteClipboardIgnoredWhileDisabled() {
        val h = Harness()
        h.manager.setEnabled(false)
        h.manager.onRemoteClipboard("secret")
        assertTrue(h.platform.written.isEmpty())
    }

    @Test
    fun truncateUtf8KeepsMultibyteBoundaries() {
        val input = "a" + "鲸".repeat(20_000) // 1 + 60_000 bytes
        val out = ClipboardSyncManager.truncateUtf8(input)
        assertTrue(out.toByteArray(Charsets.UTF_8).size <= ClipboardSyncManager.MAX_CLIPBOARD_TEXT_BYTES)
        assertTrue(out.none { it.code == 0xFFFD })
        assertTrue(input.startsWith(out))
        assertEquals(1 + 3 * 16_383, out.toByteArray(Charsets.UTF_8).size)
    }

    @Test
    fun truncateUtf8KeepsExactLimitAndFourByteCodePoints() {
        val exact = "鲸".repeat(16_384) // exactly 48 KiB
        assertEquals(exact, ClipboardSyncManager.truncateUtf8(exact))

        val emoji = "a" + "🐳".repeat(12_288) // 1 + 49_152 bytes
        val out = ClipboardSyncManager.truncateUtf8(emoji)
        assertEquals(1 + 4 * 12_287, out.toByteArray(Charsets.UTF_8).size)
        assertTrue(out.none { it.code == 0xFFFD })
        assertTrue(out.endsWith("🐳"))
    }

    @Test
    fun publishedPayloadIsTruncatedToTheControlBudget() {
        val h = Harness()
        h.platform.copy("鲸".repeat(20_000))
        assertEquals(1, h.published.size)
        assertTrue(
            h.published.single().toByteArray(Charsets.UTF_8).size <=
                ClipboardSyncManager.MAX_CLIPBOARD_TEXT_BYTES,
        )
    }

    @Test
    fun contentHashIsStableAndDistinct() {
        assertEquals(
            ClipboardSyncManager.contentHash("a鲸"),
            ClipboardSyncManager.contentHash("a鲸"),
        )
        assertNotEquals(
            ClipboardSyncManager.contentHash("abc"),
            ClipboardSyncManager.contentHash("abd"),
        )
    }
}
