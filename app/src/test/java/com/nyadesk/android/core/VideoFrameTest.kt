package com.nyadesk.android.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

class VideoFrameTest {

    @Test
    fun roundTrip30ByteLittleEndianHeaderAndNal() {
        val sessionId = 0x1122334455667788UL
        val seq = 0x0102030405060708UL
        val flags = VideoFrame.buildFlags(
            keyframe = true,
            config = true,
            screenChanged = true,
            codecId = VideoFrame.CODEC_HEVC,
            bt709 = true,
            fullRange = true,
        )
        val screen = 2
        val width = 2560
        val height = 1440
        val ptsUs = 0x0011223344556677UL
        val nal = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01)

        val frame = VideoFrame(
            sessionId = sessionId,
            seq = seq,
            flags = flags,
            screen = screen,
            width = width,
            height = height,
            ptsUs = ptsUs,
            nal = nal,
        )

        val raw = frame.toBytes()
        assertEquals(VideoFrame.HEADER_SIZE + nal.size, raw.size)
        assertEquals(30, VideoFrame.HEADER_SIZE)

        // Verify exact byte offsets & little-endian layout per proto/protocol.md §2.3
        val buf = ByteBuffer.wrap(raw).order(ByteOrder.LITTLE_ENDIAN)
        assertEquals(sessionId.toLong(), buf.getLong(0))
        assertEquals(seq.toLong(), buf.getLong(8))
        assertEquals(flags, raw[16].toInt() and 0xFF)
        assertEquals(screen, raw[17].toInt() and 0xFF)
        assertEquals(width, buf.getShort(18).toInt() and 0xFFFF)
        assertEquals(height, buf.getShort(20).toInt() and 0xFFFF)
        assertEquals(ptsUs.toLong(), buf.getLong(22))
        assertArrayEquals(nal, raw.copyOfRange(30, raw.size))

        // Verify parse round-trip
        val parsed = VideoFrame.parse(raw)
        assertEquals(frame, parsed)
        assertTrue(parsed.isKeyframe)
        assertTrue(parsed.isConfig)
        assertTrue(parsed.isScreenChanged)
        assertEquals(VideoFrame.CODEC_HEVC, parsed.codecId)
        assertEquals("video/hevc", parsed.codecMimeType)
        assertTrue(parsed.isBt709)
        assertTrue(parsed.isFullRange)
    }

    @Test
    fun flagBitPositionsMatchProtocolV02Spec() {
        assertEquals(0x01, VideoFrame.FLAG_KEYFRAME)
        assertEquals(0x02, VideoFrame.FLAG_CONFIG)
        assertEquals(0x04, VideoFrame.FLAG_SCREEN_CHANGED)
        assertEquals(0x18, VideoFrame.CODEC_MASK)
        assertEquals(3, VideoFrame.CODEC_SHIFT)
        assertEquals(0x20, VideoFrame.FLAG_COLOR_BT709)
        assertEquals(0x40, VideoFrame.FLAG_COLOR_FULL_RANGE)

        val h264Key = VideoFrame.buildFlags(keyframe = true, codecId = VideoFrame.CODEC_H264)
        assertEquals(0x09, h264Key) // bit 0 (0x01) + codec 1<<3 (0x08)

        val hevcPFrame = VideoFrame.buildFlags(codecId = VideoFrame.CODEC_HEVC, bt709 = true)
        assertEquals(0x30, hevcPFrame) // codec 2<<3 (0x10) + bt709 (0x20)

        val av1Full = VideoFrame.buildFlags(
            keyframe = true,
            config = true,
            codecId = VideoFrame.CODEC_AV1,
            fullRange = true,
        )
        assertEquals(0x5B, av1Full) // 0x01 | 0x02 | (3<<3=0x18) | 0x40

        val hdr = VideoFrameHeader(
            sessionId = 1UL,
            seq = 2UL,
            flags = hevcPFrame,
            screen = 0,
            width = 1920,
            height = 1080,
            ptsUs = 33333UL,
        )
        assertFalse(hdr.isKeyframe)
        assertFalse(hdr.isConfig)
        assertFalse(hdr.isScreenChanged)
        assertEquals(VideoFrame.CODEC_HEVC, hdr.codecId)
        assertTrue(hdr.isBt709)
        assertFalse(hdr.isFullRange)
    }

    @Test
    fun unsignedHighBitValuesPreserveExactBits() {
        val maxU64 = ULong.MAX_VALUE
        val highWidth = 65535
        val highHeight = 40000
        val frame = VideoFrame(
            sessionId = maxU64,
            seq = 0x8000000000000001UL,
            flags = VideoFrame.buildFlags(codecId = VideoFrame.CODEC_H264),
            screen = 255,
            width = highWidth,
            height = highHeight,
            ptsUs = 0xFEDCBA9876543210UL,
            nal = byteArrayOf(0x00, 0x00, 0x01, 0x65),
        )
        val parsed = VideoFrame.parse(frame.toBytes())
        assertEquals(maxU64, parsed.sessionId)
        assertEquals(0x8000000000000001UL, parsed.seq)
        assertEquals(255, parsed.screen)
        assertEquals(highWidth, parsed.width)
        assertEquals(highHeight, parsed.height)
        assertEquals(0xFEDCBA9876543210UL, parsed.ptsUs)
    }

    @Test(expected = IllegalArgumentException::class)
    fun parseRejectsTruncatedPacket() {
        VideoFrame.parse(ByteArray(29))
    }

    @Test
    fun parseWithOffsetAndLengthSlice() {
        val frame = VideoFrame(
            sessionId = 42UL,
            seq = 7UL,
            flags = VideoFrame.buildFlags(keyframe = true, codecId = VideoFrame.CODEC_H264),
            screen = 1,
            width = 1280,
            height = 720,
            ptsUs = 1000UL,
            nal = byteArrayOf(1, 2, 3, 4, 5),
        )
        val encoded = frame.toBytes()
        val padded = ByteArray(10 + encoded.size + 6)
        System.arraycopy(encoded, 0, padded, 10, encoded.size)

        val parsed = VideoFrame.parse(padded, offset = 10, length = encoded.size)
        assertEquals(frame, parsed)
    }
}
