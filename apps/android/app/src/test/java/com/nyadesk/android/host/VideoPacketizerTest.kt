package com.nyadesk.android.host

import com.nyadesk.android.core.VideoFrame
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class VideoPacketizerTest {

    @Test
    fun resolutionScalerPreservesAspectRatioOrientationAnd16PxAlignment() {
        // Landscape 4K -> 1080p (1920x1080 -> 1920x1072, 16px aligned)
        val (w1080, h1080) = ResolutionScaler.computeForPreset(3840, 2160, "1080p")
        assertEquals(1920, w1080)
        assertEquals(1072, h1080)
        assertEquals(0, w1080 % 16)
        assertEquals(0, h1080 % 16)

        // Landscape 4K -> native (3840x2160, already 16px aligned)
        val (wNative, hNative) = ResolutionScaler.computeForPreset(3840, 2160, "native")
        assertEquals(3840, wNative)
        assertEquals(2160, hNative)
        assertEquals(0, wNative % 16)
        assertEquals(0, hNative % 16)

        // Landscape 2560x1440 -> 720p (1280x720, 16px aligned)
        assertEquals(1280 to 720, ResolutionScaler.computeForPreset(2560, 1440, "720p"))

        // Landscape 1920x1080 -> 540p (960x540 -> 960x528, 16px aligned)
        val (w540, h540) = ResolutionScaler.computeForPreset(1920, 1080, "540p")
        assertEquals(960, w540)
        assertEquals(528, h540)
        assertEquals(0, w540 % 16)
        assertEquals(0, h540 % 16)

        // Portrait Android phone 1080x2400 -> 720p fits inside 720x1280 => 576x1280 (16px aligned)
        val (pw720, ph720) = ResolutionScaler.computeForPreset(1080, 2400, "720p")
        assertEquals(576, pw720)
        assertEquals(1280, ph720)
        assertEquals(0, pw720 % 16)
        assertEquals(0, ph720 % 16)

        // Portrait 1080x2400 -> auto (1200x1920) => 864x1920 (16px aligned)
        val (pwAuto, phAuto) = ResolutionScaler.computeForPreset(1080, 2400, "auto")
        assertEquals(864, pwAuto)
        assertEquals(1920, phAuto)
        assertEquals(0, pwAuto % 16)
        assertEquals(0, phAuto % 16)

        // Rotated landscape 2400x1080 -> auto (1920x1200) => 1920x864 (16px aligned)
        val (lwAuto, lhAuto) = ResolutionScaler.computeForPreset(2400, 1080, "auto")
        assertEquals(1920, lwAuto)
        assertEquals(864, lhAuto)
        assertEquals(0, lwAuto % 16)
        assertEquals(0, lhAuto % 16)

        // Odd source smaller than cap never upscales and floors to 16px multiple
        val (ow, oh) = ResolutionScaler.computeEncoderSize(721, 405, 1280, 720)
        assertEquals(720, ow)
        assertEquals(400, oh)
        assertEquals(0, ow % 16)
        assertEquals(0, oh % 16)
    }

    @Test
    fun packetizerCachesSpsPpsPrependsToEveryKeyframeAndSets30ByteHeader() {
        val sessionId = 0x1122334455667788UL
        val packetizer = VideoPacketizer(
            sessionId = sessionId,
            codecId = VideoFrame.CODEC_H264,
            bt709 = true,
            fullRange = false,
        )

        val spsPps = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E, 0x00, 0x00, 0x00, 0x01, 0x68, 0xCE.toByte())
        // Codec config buffer is cached and does not emit a standalone frame
        assertNull(
            packetizer.packetize(
                nalBytes = spsPps,
                width = 1280,
                height = 720,
                ptsUs = 0UL,
                isKeyframe = false,
                isCodecConfig = true,
            ),
        )
        assertTrue(packetizer.hasCachedConfig)

        // First IDR: receives prepended SPS/PPS + FLAG_KEYFRAME | FLAG_CONFIG | FLAG_SCREEN_CHANGED
        val idr1 = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x65, 0x88.toByte(), 0x01)
        val raw1 = packetizer.packetize(
            nalBytes = idr1,
            width = 1280,
            height = 720,
            screen = 0,
            ptsUs = 1000UL,
            isKeyframe = true,
        )
        assertNotNull(raw1)
        val frame1 = VideoFrame.parse(raw1!!)
        assertEquals(sessionId, frame1.sessionId)
        assertEquals(0UL, frame1.seq)
        assertEquals(1280, frame1.width)
        assertEquals(720, frame1.height)
        assertEquals(1000UL, frame1.ptsUs)
        assertTrue(frame1.isKeyframe)
        assertTrue(frame1.isConfig)
        assertTrue(frame1.isScreenChanged)
        assertEquals(VideoFrame.CODEC_H264, frame1.codecId)
        assertTrue(frame1.isBt709)
        assertFalse(frame1.isFullRange)
        assertArrayEquals(spsPps + idr1, frame1.nal)

        // Subsequent P-frame: no config prepend, screenChanged cleared, seq increments
        val pFrame = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x41, 0x9A.toByte())
        val raw2 = packetizer.packetize(
            nalBytes = pFrame,
            width = 1280,
            height = 720,
            screen = 0,
            ptsUs = 17_666UL,
            isKeyframe = false,
        )
        val frame2 = VideoFrame.parse(raw2!!)
        assertEquals(1UL, frame2.seq)
        assertFalse(frame2.isKeyframe)
        assertFalse(frame2.isConfig)
        assertFalse(frame2.isScreenChanged)
        assertArrayEquals(pFrame, frame2.nal)

        // Second IDR after orientation change: prepends cached SPS/PPS AND sets FLAG_SCREEN_CHANGED
        val idr2 = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x65, 0x99.toByte())
        val raw3 = packetizer.packetize(
            nalBytes = idr2,
            width = 720,
            height = 1280,
            screen = 0,
            ptsUs = 34_000UL,
            isKeyframe = true,
        )
        val frame3 = VideoFrame.parse(raw3!!)
        assertEquals(2UL, frame3.seq)
        assertTrue(frame3.isKeyframe)
        assertTrue(frame3.isConfig)
        assertTrue(frame3.isScreenChanged)
        assertEquals(720, frame3.width)
        assertEquals(1280, frame3.height)
        assertArrayEquals(spsPps + idr2, frame3.nal)
    }

    @Test
    fun hevcInlineParameterSetsAreNotDoublePrependedAndSeqSurvivesReconfig() {
        val packetizer = VideoPacketizer(
            sessionId = 99UL,
            codecId = VideoFrame.CODEC_HEVC,
            bt709 = true,
            fullRange = false,
        )
        // HEVC VPS NAL header: type 32 => (32 << 1) = 0x40
        val vpsSpsPps = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C)
        packetizer.updateCodecConfig(vpsSpsPps)

        val inlineIdr = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x00, 0x00, 0x00, 0x01, 0x26, 0x01)
        val raw = packetizer.packetize(
            nalBytes = inlineIdr,
            width = 1920,
            height = 1080,
            ptsUs = 500UL,
            isKeyframe = true,
        )!!
        val frame = VideoFrame.parse(raw)
        assertEquals(VideoFrame.CODEC_HEVC, frame.codecId)
        assertTrue(frame.isKeyframe)
        assertTrue(frame.isConfig)
        // Inline VPS detected -> not duplicated
        assertArrayEquals(inlineIdr, frame.nal)

        // After reconfig, seq stays monotonic and screenChanged re-triggers
        packetizer.onEncoderReconfigured(VideoFrame.CODEC_H264)
        val nextRaw = packetizer.packetize(
            nalBytes = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x65, 0x01),
            width = 1920,
            height = 1080,
            ptsUs = 1000UL,
            isKeyframe = true,
        )!!
        val nextFrame = VideoFrame.parse(nextRaw)
        assertEquals(1UL, nextFrame.seq)
        assertEquals(VideoFrame.CODEC_H264, nextFrame.codecId)
        assertTrue(nextFrame.isScreenChanged)
    }

    @Test
    fun preparePacketProducesBytesIdenticalToPacketizeForTheSameAccessUnit() {
        val cachedConfig = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E)
        val withStartCode = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x65, 0x88.toByte(), 0x01, 0x02)
        val withoutStartCode = byteArrayOf(0x65, 0x88.toByte(), 0x01, 0x02)
        val interFrame = byteArrayOf(0x00, 0x00, 0x01, 0x41, 0x9A.toByte(), 0x03)

        data class Case(val nal: ByteArray, val keyframe: Boolean, val hasStartCode: Boolean, val firstByte: Int)

        val cases = listOf(
            // Keyframe whose payload has no inline parameter sets -> config gets prepended.
            Case(withStartCode, true, true, 0x65),
            // Keyframe that already carries SPS inline -> no prepend.
            Case(
                byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x00, 0x00, 0x01, 0x65, 0x01),
                true, true, 0x67,
            ),
            // Inter frame, 3-byte start code retained as-is.
            Case(interFrame, false, true, 0x41),
            // Buffer without any start code -> one is synthesised.
            Case(withoutStartCode, true, false, 0x65),
        )

        for (case in cases) {
            val viaPacketize = VideoPacketizer(sessionId = 5UL, codecId = VideoFrame.CODEC_H264).apply {
                updateCodecConfig(cachedConfig)
            }
            val expected = viaPacketize.packetize(
                nalBytes = case.nal,
                width = 1080,
                height = 1920,
                screen = 0,
                ptsUs = 12_345UL,
                isKeyframe = case.keyframe,
            )

            val viaPrepare = VideoPacketizer(sessionId = 5UL, codecId = VideoFrame.CODEC_H264).apply {
                updateCodecConfig(cachedConfig)
            }
            val slot = viaPrepare.preparePacket(
                nalSize = case.nal.size,
                width = 1080,
                height = 1920,
                screen = 0,
                ptsUs = 12_345UL,
                isKeyframe = case.keyframe,
                hasStartCode = case.hasStartCode,
                firstNalHeaderByte = case.firstByte,
            )
            assertNotNull(slot)
            assertEquals(case.nal.size, slot!!.capacity)
            System.arraycopy(case.nal, 0, slot.packet, slot.payloadOffset, case.nal.size)

            assertArrayEquals(expected, slot.packet)
            // seq must advance identically on both paths.
            assertEquals(viaPacketize.currentSeq, viaPrepare.currentSeq)
        }
    }

    @Test
    fun annexBStartCodeLengthDistinguishesThreeAndFourBytePrefixes() {
        fun len(vararg b: Int) = VideoPacketizer.annexBStartCodeLength(b.map { it.toByte() }.toByteArray())

        // 4-byte prefix: 00 00 00 01. It must NOT be read as a 3-byte prefix with a zero header.
        assertEquals(4, len(0x00, 0x00, 0x00, 0x01, 0x67, 0x42))
        assertEquals(4, len(0x00, 0x00, 0x00, 0x01))
        // 3-byte prefix: 00 00 01, including a following header byte equal to 0x01.
        assertEquals(3, len(0x00, 0x00, 0x01, 0x67))
        assertEquals(3, len(0x00, 0x00, 0x01, 0x01))
        assertEquals(3, len(0x00, 0x00, 0x01))
        // No prefix: raw NAL, five leading zero bytes (invalid Annex-B), short buffers, empty.
        assertEquals(0, len(0x67, 0x42, 0x00, 0x01))
        assertEquals(0, len(0x41))
        assertEquals(0, len(0x00, 0x00))
        assertEquals(0, len(0x00, 0x00, 0x00))
        assertEquals(0, len(0x00, 0x00, 0x00, 0x00, 0x01))
        assertEquals(0, VideoPacketizer.annexBStartCodeLength(ByteArray(0)))

        // Offset-aware forms keep the absolute index.
        val shifted = byteArrayOf(0x7A, 0x00, 0x00, 0x00, 0x01, 0x65, 0x01)
        assertEquals(4, VideoPacketizer.annexBStartCodeLength(shifted, 1))
        assertTrue(VideoPacketizer.hasAnnexBStartCode(shifted, 1))
        assertFalse(VideoPacketizer.hasAnnexBStartCode(shifted, 0))
        assertFalse(VideoPacketizer.hasAnnexBStartCode(byteArrayOf(0x00, 0x00, 0x00, 0x00, 0x01)))
        assertEquals(0, VideoPacketizer.annexBStartCodeLength(shifted, shifted.size))
    }

    @Test
    fun fourByteStartCodeIsNeverDoublePrependedAndInlineParameterSetsAreDetected() {
        val cachedConfig = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E, 0x00, 0x00, 0x00, 0x01, 0x68, 0xCE.toByte())
        val fourByteIdr = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x65, 0x88.toByte(), 0x84.toByte(), 0x21)

        val plain = VideoPacketizer(sessionId = 7UL, codecId = VideoFrame.CODEC_H264).apply {
            updateCodecConfig(cachedConfig)
        }
        val plainFrame = VideoFrame.parse(
            plain.packetize(fourByteIdr, 1280, 720, ptsUs = 33_000UL, isKeyframe = true)!!,
        )
        assertTrue(plainFrame.isConfig)
        // Exactly one 4-byte prefix in front of the IDR: the cached config followed by the untouched NAL.
        assertArrayEquals(cachedConfig + fourByteIdr, plainFrame.nal)
        assertEquals(0x65, plainFrame.nal[cachedConfig.size + 4].toInt() and 0xFF)

        // A keyframe with SPS inline (4-byte prefix) must not get the cached config prepended.
        val inline = VideoPacketizer(sessionId = 7UL, codecId = VideoFrame.CODEC_H264)
        inline.updateCodecConfig(cachedConfig)
        val inlineNal = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E) + fourByteIdr
        val inlineFrame = VideoFrame.parse(inline.packetize(inlineNal, 1280, 720, ptsUs = 1UL, isKeyframe = true)!!)
        assertTrue(inlineFrame.isConfig)
        assertArrayEquals(inlineNal, inlineFrame.nal)

        // 3-byte prefixes keep working alongside the 4-byte form.
        val threeByte = VideoPacketizer(sessionId = 7UL, codecId = VideoFrame.CODEC_H264)
        threeByte.updateCodecConfig(cachedConfig)
        val threeByteIdr = byteArrayOf(0x00, 0x00, 0x01, 0x65, 0x88.toByte())
        val threeFrame = VideoFrame.parse(threeByte.packetize(threeByteIdr, 1280, 720, ptsUs = 1UL, isKeyframe = true)!!)
        assertTrue(threeFrame.isConfig)
        assertArrayEquals(cachedConfig + threeByteIdr, threeFrame.nal)

        // HEVC with a 4-byte start code and an inline VPS (type 32) is detected too.
        val hevc = VideoPacketizer(sessionId = 7UL, codecId = VideoFrame.CODEC_HEVC)
        hevc.updateCodecConfig(byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C))
        val hevcInline = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x00, 0x00, 0x00, 0x01, 0x26, 0x01)
        val hevcFrame = VideoFrame.parse(hevc.packetize(hevcInline, 1920, 1080, ptsUs = 1UL, isKeyframe = true)!!)
        assertTrue(hevcFrame.isConfig)
        assertArrayEquals(hevcInline, hevcFrame.nal)

        // preparePacket's already-extracted header byte classifies the same way (encoder inline path).
        val prepared = VideoPacketizer(sessionId = 7UL, codecId = VideoFrame.CODEC_H264).apply {
            updateCodecConfig(cachedConfig)
        }
        val slot = prepared.preparePacket(
            nalSize = fourByteIdr.size,
            width = 1280,
            height = 720,
            screen = 0,
            ptsUs = 33_000UL,
            isKeyframe = true,
            hasStartCode = true,
            firstNalHeaderByte = 0x65,
        )!!
        val rebuilt = slot.packet.copyOf()
        System.arraycopy(fourByteIdr, 0, rebuilt, slot.payloadOffset, fourByteIdr.size)
        assertArrayEquals(
            VideoFrame.parse(plain.packetize(fourByteIdr, 1280, 720, ptsUs = 33_000UL, isKeyframe = true)!!).nal,
            rebuilt.copyOfRange(VideoFrame.HEADER_SIZE, rebuilt.size),
        )
    }
    @Test
    fun preparePacketRejectsOversizedAccessUnitWithoutAdvancingSeq() {
        val packetizer = VideoPacketizer(sessionId = 1UL, codecId = VideoFrame.CODEC_H264)
        val seqBefore = packetizer.currentSeq
        val slot = packetizer.preparePacket(
            nalSize = VideoFrame.MAX_FRAME_BYTES,
            width = 1920,
            height = 1080,
            screen = 0,
            ptsUs = 0UL,
            isKeyframe = false,
            hasStartCode = true,
            firstNalHeaderByte = 0x41,
        )
        assertNull(slot)
        assertEquals(seqBefore, packetizer.currentSeq)
        assertNull(
            packetizer.preparePacket(
                nalSize = 0, width = 1920, height = 1080, screen = 0, ptsUs = 0UL,
                isKeyframe = false, hasStartCode = true, firstNalHeaderByte = 0x41,
            ),
        )
    }
}
