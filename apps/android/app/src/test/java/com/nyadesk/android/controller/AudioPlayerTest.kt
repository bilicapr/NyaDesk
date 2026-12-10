package com.nyadesk.android.controller

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AudioPlayerTest {

    @Test
    fun frameQueueDropsOldestWhenFull() {
        val queue = AudioFrameQueue(2)
        queue.offer(byteArrayOf(1))
        queue.offer(byteArrayOf(2))
        queue.offer(byteArrayOf(3))
        assertEquals(2, queue.size)
        assertArrayEquals(byteArrayOf(2), queue.poll(0))
        assertArrayEquals(byteArrayOf(3), queue.poll(0))
    }

    @Test
    fun frameQueueClearDropsBufferedFrames() {
        val queue = AudioFrameQueue(4)
        queue.offer(byteArrayOf(1))
        queue.clear()
        assertEquals(0, queue.size)
        assertNull(queue.poll(0))
    }

    @Test
    fun mutedPlayerRejectsFrames() {
        val player = AudioPlayer(queueCapacity = 2) { _, _ -> null }
        player.setMuted(true)
        assertTrue(player.isMuted)
        assertFalse(player.onPcm(ByteArray(320), 16000, 1))
        player.release()
    }

    @Test
    fun firstFrameFixesFormatAndMismatchesAreDropped() {
        val player = AudioPlayer(queueCapacity = 2) { _, _ -> null }
        assertTrue(player.onPcm(ByteArray(320), 16000, 1))
        assertFalse(player.onPcm(ByteArray(320), 48000, 2))
        player.release()
    }
}
