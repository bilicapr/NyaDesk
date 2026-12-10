package com.nyadesk.android.controller

import com.nyadesk.android.core.VideoFrame
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test

class VideoFrameGateTest {

    private val h264Sps = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1E)
    private val h264Pps = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x68, 0xCE.toByte(), 0x38, 0x80.toByte())
    private val h264Idr = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x65, 0x88.toByte(), 0x84.toByte(), 0x01)
    private val h264PFrame = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x41, 0x9A.toByte(), 0x01, 0x02)

    private val hevcVps = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x40, 0x01, 0x0C, 0x01) // nalType=32
    private val hevcSps = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x42, 0x01, 0x01, 0x02) // nalType=33
    private val hevcPps = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x44, 0x01, 0xC1.toByte(), 0x73) // nalType=34
    private val hevcIdr = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x26, 0x01, 0xAF.toByte(), 0x01) // nalType=19

    private fun makeFrame(
        sessionId: ULong = 42uL,
        seq: ULong = 1uL,
        keyframe: Boolean = false,
        config: Boolean = false,
        screenChanged: Boolean = false,
        codecId: Int = VideoFrame.CODEC_H264,
        bt709: Boolean = true,
        fullRange: Boolean = false,
        width: Int = 1920,
        height: Int = 1080,
        nal: ByteArray = h264PFrame,
    ): VideoFrame {
        val flags = VideoFrame.buildFlags(
            keyframe = keyframe,
            config = config,
            screenChanged = screenChanged,
            codecId = codecId,
            bt709 = bt709,
            fullRange = fullRange,
        )
        val raw = VideoFrame(
            sessionId = sessionId,
            seq = seq,
            flags = flags,
            screen = 0,
            width = width,
            height = height,
            ptsUs = seq * 16_666uL,
            nal = nal,
        ).toBytes()
        return VideoFrame.parse(raw)
    }

    @Test
    fun dropsNonKeyframesUntilFirstIdrAndThrottlesForceIdr() {
        val gate = VideoFrameGate(idrCooldownMs = 400L)
        gate.setExpectedSessionId(42uL)

        // First P-frame dropped & triggers force_idr
        val d1 = gate.evaluate(makeFrame(seq = 1uL, keyframe = false, nal = h264PFrame), nowMs = 1000L)
        assertTrue(d1 is VideoFrameGate.Decision.Drop)
        assertEquals(VideoFrameGate.DropReason.AWAITING_IDR, (d1 as VideoFrameGate.Decision.Drop).reason)
        assertTrue(d1.requestForceIdr)

        // Second P-frame within cooldown dropped without spamming force_idr
        val d2 = gate.evaluate(makeFrame(seq = 2uL, keyframe = false, nal = h264PFrame), nowMs = 1100L)
        assertTrue(d2 is VideoFrameGate.Decision.Drop)
        assertFalse((d2 as VideoFrameGate.Decision.Drop).requestForceIdr)

        // Third P-frame after cooldown triggers force_idr again
        val d3 = gate.evaluate(makeFrame(seq = 3uL, keyframe = false, nal = h264PFrame), nowMs = 1500L)
        assertTrue((d3 as VideoFrameGate.Decision.Drop).requestForceIdr)

        // IDR arrives -> accepted with needsReconfigure=true and exits awaitingIdr
        val d4 = gate.evaluate(makeFrame(seq = 4uL, keyframe = true, nal = h264Sps + h264Pps + h264Idr), nowMs = 1550L)
        assertTrue(d4 is VideoFrameGate.Decision.Decode)
        val dec = d4 as VideoFrameGate.Decision.Decode
        assertTrue(dec.isKeyframe)
        assertTrue(dec.needsReconfigure)
        assertFalse(gate.awaitingIdr)
        assertNotNull(dec.csd?.csd0)
        assertNotNull(dec.csd?.csd1)

        // Subsequent P-frame accepted without reconfigure
        val d5 = gate.evaluate(makeFrame(seq = 5uL, keyframe = false, nal = h264PFrame), nowMs = 1566L)
        assertTrue(d5 is VideoFrameGate.Decision.Decode)
        assertFalse((d5 as VideoFrameGate.Decision.Decode).needsReconfigure)
    }

    @Test
    fun filtersWrongSessionId() {
        val gate = VideoFrameGate()
        gate.setExpectedSessionId(100uL)

        val d = gate.evaluate(makeFrame(sessionId = 999uL, seq = 1uL, keyframe = true, nal = h264Idr), nowMs = 100L)
        assertTrue(d is VideoFrameGate.Decision.Drop)
        assertEquals(VideoFrameGate.DropReason.SESSION_MISMATCH, (d as VideoFrameGate.Decision.Drop).reason)
        assertFalse(d.requestForceIdr)
    }

    @Test
    fun cachesConfigFrameAndPrependsCsdToKeyframe() {
        val gate = VideoFrameGate()
        gate.setExpectedSessionId(42uL)

        // Config-only packet with SPS+PPS
        val cfg = makeFrame(seq = 1uL, config = true, keyframe = false, nal = h264Sps + h264Pps)
        val dCfg = gate.evaluate(cfg, nowMs = 100L)
        assertTrue(dCfg is VideoFrameGate.Decision.ConfigOnly)
        assertNotNull(gate.cachedCsd)

        // IDR without inline SPS/PPS -> gate automatically prepends cached SPS+PPS
        val idrOnly = makeFrame(seq = 2uL, keyframe = true, nal = h264Idr)
        val dIdr = gate.evaluate(idrOnly, nowMs = 120L) as VideoFrameGate.Decision.Decode
        assertArrayEquals(h264Sps + h264Pps + h264Idr, dIdr.payload)
    }

    @Test
    fun extractsHevcVpsSpsPpsAndHandlesCodecSwitchReconfigure() {
        val gate = VideoFrameGate()
        gate.setExpectedSessionId(42uL)

        // Start on H.264 1920x1080
        val d1 = gate.evaluate(makeFrame(seq = 1uL, keyframe = true, codecId = VideoFrame.CODEC_H264, nal = h264Sps + h264Pps + h264Idr), nowMs = 100L)
        assertTrue(d1 is VideoFrameGate.Decision.Decode)

        // Switch dynamically to HEVC 2560x1440 full-range
        val hevcFrame = makeFrame(
            seq = 2uL,
            keyframe = true,
            config = true,
            codecId = VideoFrame.CODEC_HEVC,
            bt709 = true,
            fullRange = true,
            width = 2560,
            height = 1440,
            nal = hevcVps + hevcSps + hevcPps + hevcIdr,
        )
        val d2 = gate.evaluate(hevcFrame, nowMs = 200L) as VideoFrameGate.Decision.Decode
        assertTrue(d2.needsReconfigure)
        assertEquals(VideoFrame.CODEC_HEVC, d2.config.codecId)
        assertEquals(2560, d2.config.width)
        assertEquals(1440, d2.config.height)
        assertTrue(d2.config.bt709)
        assertTrue(d2.config.fullRange)
        assertArrayEquals(hevcVps + hevcSps + hevcPps, d2.csd?.csd0)
    }

    @Test
    fun sequenceGapAndQueueOverflowTriggerIdrRecoveryAndFreshIdrSupersedesQueue() {
        val gate = VideoFrameGate(idrCooldownMs = 200L, maxPendingFrames = 4, maxQueueLatencyMs = 100L)
        gate.setExpectedSessionId(42uL)

        // Initial IDR
        assertTrue(gate.evaluate(makeFrame(seq = 1uL, keyframe = true, nal = h264Idr), nowMs = 100L) is VideoFrameGate.Decision.Decode)

        // Sequence jump 1 -> 5 on P-frame drops & asks for IDR
        val gap = gate.evaluate(makeFrame(seq = 5uL, keyframe = false, nal = h264PFrame), nowMs = 200L)
        assertTrue(gap is VideoFrameGate.Decision.Drop)
        assertEquals(VideoFrameGate.DropReason.AWAITING_IDR, (gap as VideoFrameGate.Decision.Drop).reason)
        assertTrue(gap.requestForceIdr)
        assertEquals(3L, gate.lostFrameCount)

        // Fresh IDR while queue has stale items clears queue first
        val recovery = gate.evaluate(
            makeFrame(seq = 6uL, keyframe = true, nal = h264Idr),
            nowMs = 250L,
            currentQueueSize = 3,
        ) as VideoFrameGate.Decision.Decode
        assertTrue(recovery.clearQueueFirst)

        // Latency overflow on P-frame drops & requests IDR
        val ovf = gate.evaluate(
            makeFrame(seq = 7uL, keyframe = false, nal = h264PFrame),
            nowMs = 600L,
            currentQueueSize = 2,
            oldestQueuedAgeMs = 150L,
        )
        assertTrue(ovf is VideoFrameGate.Decision.Drop)
        assertEquals(VideoFrameGate.DropReason.QUEUE_OVERFLOW, (ovf as VideoFrameGate.Decision.Drop).reason)
        assertTrue(ovf.requestForceIdr)
    }

    @Test
    fun screenChangedAndCodecColorFlagsTriggerExpectedSelectionAndReconfigure() {
        val gate = VideoFrameGate(idrCooldownMs = 100L)
        gate.setExpectedSessionId(42uL)

        // Legacy codecId=0 normalizes to H.264 (video/avc), BT.601 limited range
        assertEquals(VideoFrame.CODEC_H264, AnnexBParser.normalizeCodecId(VideoFrame.CODEC_LEGACY))
        assertEquals("video/avc", AnnexBParser.codecMimeType(VideoFrame.CODEC_LEGACY))
        assertEquals("video/hevc", AnnexBParser.codecMimeType(VideoFrame.CODEC_HEVC))
        assertEquals("video/av01", AnnexBParser.codecMimeType(VideoFrame.CODEC_AV1))

        val initial = gate.evaluate(
            makeFrame(
                seq = 1uL,
                keyframe = true,
                codecId = VideoFrame.CODEC_LEGACY,
                bt709 = false,
                fullRange = false,
                nal = h264Sps + h264Pps + h264Idr,
            ),
            nowMs = 100L,
        ) as VideoFrameGate.Decision.Decode
        assertEquals(VideoFrame.CODEC_H264, initial.config.codecId)
        assertFalse(initial.config.bt709)
        assertFalse(initial.config.fullRange)

        // FLAG_SCREEN_CHANGED on a non-keyframe waits for IDR and triggers force_idr
        val screenChangeP = gate.evaluate(
            makeFrame(
                seq = 2uL,
                keyframe = false,
                screenChanged = true,
                bt709 = false,
                fullRange = false,
                nal = h264PFrame,
            ),
            nowMs = 250L,
        )
        assertTrue(screenChangeP is VideoFrameGate.Decision.Drop)
        assertEquals(VideoFrameGate.DropReason.AWAITING_IDR, (screenChangeP as VideoFrameGate.Decision.Drop).reason)
        assertTrue(screenChangeP.requestForceIdr)

        // Subsequent keyframe with FLAG_SCREEN_CHANGED forces reconfigure even at identical resolution
        val screenChangeIdr = gate.evaluate(
            makeFrame(
                seq = 3uL,
                keyframe = true,
                screenChanged = true,
                bt709 = false,
                fullRange = false,
                nal = h264Idr,
            ),
            nowMs = 300L,
        ) as VideoFrameGate.Decision.Decode
        assertTrue(screenChangeIdr.needsReconfigure)
    }
}
