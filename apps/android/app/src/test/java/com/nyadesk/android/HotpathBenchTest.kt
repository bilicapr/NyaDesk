package com.nyadesk.android

import com.nyadesk.android.controller.AnnexBParser
import com.nyadesk.android.controller.VideoFrameGate
import com.nyadesk.android.core.VideoFrame
import com.nyadesk.android.host.VideoPacketizer
import org.junit.Test
import kotlin.random.Random
import kotlin.system.measureNanoTime

/**
 * Hot-path benchmark for the Android capture/encode pipeline.
 *
 * Not an assertion test: prints us/op so numbers can be compared before/after a change.
 * Each phase runs a JIT warm-up and then reports the **median of [rounds] measured rounds**,
 * because a single un-warmed `measureNanoTime` is dominated by interpreter/C1 time and GC.
 *
 * Measured on a desktop JVM, so the absolute values only bound the Android/ART picture;
 * the ratios between the two implementations are what this bench is for.
 */
class HotpathBenchTest {

    private fun syntheticAu(codecId: Int, sizeBytes: Int, keyframe: Boolean, random: Random): ByteArray {
        // Build a realistic-ish access unit: start code + a handful of NAL units.
        val out = java.io.ByteArrayOutputStream(sizeBytes + 64)
        fun start() = out.write(byteArrayOf(0, 0, 0, 1))
        fun payload(n: Int) {
            val b = ByteArray(n)
            random.nextBytes(b)
            out.write(b)
        }
        if (codecId == VideoFrame.CODEC_HEVC) {
            if (keyframe) {
                start(); out.write(0x40); payload(20) // VPS (32<<1)
                start(); out.write(0x42); payload(24) // SPS (33<<1)
                start(); out.write(0x44); payload(8)  // PPS (34<<1)
            }
            start(); out.write(if (keyframe) 0x26 else 0x02) // IDR_W_RADL or TRAIL_R
            payload(sizeBytes - out.size())
        } else {
            if (keyframe) {
                start(); out.write(0x67); payload(20) // SPS
                start(); out.write(0x68); payload(6)  // PPS
            }
            start(); out.write(if (keyframe) 0x65 else 0x41) // IDR or non-IDR slice
            payload(sizeBytes - out.size())
        }
        return out.toByteArray()
    }

    private val warmupIters = 3_000
    private val rounds = 7
    private val measuredIters = 1_000

    private inline fun bench(label: String, crossinline body: () -> Unit) {
        repeat(warmupIters) { body() }
        val samples = DoubleArray(rounds)
        for (r in 0 until rounds) {
            samples[r] = measureNanoTime { repeat(measuredIters) { body() } } / measuredIters / 1000.0
        }
        samples.sort()
        println(
            "  %-16s median=%8.3f us  min=%8.3f  max=%8.3f"
                .format(label, samples[rounds / 2], samples.first(), samples.last()),
        )
    }

    @Test
    fun benchHotPaths() {
        val random = Random(42)
        val sessions = listOf(
            Triple("1080p@8Mbps", 1080, 8_000),
            Triple("1080p@16Mbps", 1080, 16_000),
            Triple("720p@4Mbps", 720, 4_000),
        )

        for ((label, _, kbps) in sessions) {
            val avgFrame = ((kbps * 1000L / 8L) / 60L).toInt()
            val interFrame = syntheticAu(VideoFrame.CODEC_H264, avgFrame, keyframe = false, random = random)
            val keyFrame = syntheticAu(VideoFrame.CODEC_H264, avgFrame * 6, keyframe = true, random = random)
            println("--- $label  inter=${interFrame.size}B  key=${keyFrame.size}B ---")

            // 1) Host: packetizer — header + exactly one payload copy into the outgoing packet.
            val packetizer = VideoPacketizer(sessionId = 7uL, codecId = VideoFrame.CODEC_H264)
            var seq = 0uL
            bench("packetize inter") {
                packetizer.packetize(interFrame, 1920, 1080, 0, seq++, false)
            }
            bench("packetize key") {
                packetizer.packetize(keyFrame, 1920, 1080, 0, seq++, true)
            }

            // 2) Controller: single-pass scan vs. the legacy List<NalSlice> materialising API.
            var sink = 0
            bench("scan inter") { sink += AnnexBParser.scan(interFrame, VideoFrame.CODEC_H264).size }
            bench("parseList inter") { sink += AnnexBParser.parseNalUnits(interFrame, VideoFrame.CODEC_H264).size }
            bench("scan key") { sink += AnnexBParser.scan(keyFrame, VideoFrame.CODEC_H264).size }
            bench("parseList key") { sink += AnnexBParser.parseNalUnits(keyFrame, VideoFrame.CODEC_H264).size }

            // 3) Gate steady state: frames are pre-built so allocation stays out of the timed body.
            val gateFrames = Array(measuredIters) { i ->
                VideoFrame(
                    sessionId = 7uL,
                    seq = (i + 1).toULong(),
                    flags = VideoFrame.buildFlags(keyframe = false, config = false, codecId = VideoFrame.CODEC_H264),
                    screen = 0,
                    width = 1920,
                    height = 1080,
                    ptsUs = i.toULong(),
                    nal = interFrame,
                )
            }
            val gate = VideoFrameGate()
            gate.evaluate(
                VideoFrame(
                    sessionId = 7uL,
                    seq = 0uL,
                    flags = VideoFrame.buildFlags(keyframe = true, config = true, codecId = VideoFrame.CODEC_H264),
                    screen = 0,
                    width = 1920,
                    height = 1080,
                    ptsUs = 0uL,
                    nal = keyFrame,
                ),
                0L,
            )
            var idx = 0
            bench("gate.evaluate") {
                if (idx >= gateFrames.size) idx = 0
                gate.evaluate(gateFrames[idx++], 1_000L)
            }
            if (sink == Int.MIN_VALUE) println("  (sink=$sink)")
        }
    }
}
