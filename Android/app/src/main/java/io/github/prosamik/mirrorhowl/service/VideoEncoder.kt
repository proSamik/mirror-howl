package io.github.prosamik.mirrorhowl.service

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Bundle
import android.util.Log
import android.view.Surface
import io.github.prosamik.mirrorhowl.protocol.MonoClock
import io.github.prosamik.mirrorhowl.protocol.NalUnits
import io.github.prosamik.mirrorhowl.protocol.VideoCodec
import io.github.prosamik.mirrorhowl.protocol.VideoConfig
import io.github.prosamik.mirrorhowl.protocol.VideoFrame
import kotlin.math.roundToInt

/**
 * Hardware encoder tuned for live mirroring, like the iOS app's: real time, no B-frames, a keyframe at least every
 * 2 s, low-latency mode when the codec has it, HEVC when the hardware has an encoder for it (else H.264), and an
 * adaptive bit rate: 20% lower after a drop or loss, 10% higher after 5 s without one.
 *
 * Input is a Surface (the screen's VirtualDisplay or the camera renderer). Output is turned from Annex B into what
 * the protocol wants: parameter sets in a [VideoConfig] (sent again before the next keyframe when asked), frames as
 * AVCC. The pts is the capture time on the monotonic clock, in µs, which is what surface timestamps already are.
 */
class VideoEncoder(
    private val name: String,
    sourceWidth: Int,
    sourceHeight: Int,
    private val spec: Spec,
    private val onConfig: (VideoConfig) -> Unit,
    private val onFrame: (VideoFrame) -> Unit,
) {
    data class Spec(
        val maxLongEdge: Int,
        val frameRate: Int,
        val bitRate: Int,
        val minBitRate: Int,
        val maxBitRate: Int,
        val preferHevc: Boolean,
        /** Repeat the last picture after this long without a new one, so keyframe requests are served on a still screen. */
        val repeatFrameMicros: Long? = null,
        val orientation: Int = 1,
    )

    val codec: VideoCodec
    val width: Int
    val height: Int
    val inputSurface: Surface
    private val mediaCodec: MediaCodec
    @Volatile private var running = true
    private var currentSets: List<ByteArray> = emptyList()
    @Volatile private var configPending = true
    private var bitRate = spec.bitRate
    private var lastDrop = 0L
    private var lastRaise = System.currentTimeMillis()
    private val thread: Thread
    private val stats = Stats(name)

    init {
        // HEVC first when wanted; an encoder that refuses this size or format falls back to the next one.
        var made: Triple<MediaCodec, VideoCodec, Pair<Int, Int>>? = null
        var lastError: Exception? = null
        for ((info, c) in candidates(spec.preferHevc)) {
            val caps = info.getCapabilitiesForType(c.mime).videoCapabilities ?: continue
            val size = fitSize(sourceWidth, sourceHeight, spec.maxLongEdge, caps.widthAlignment, caps.heightAlignment) { tw, th -> caps.isSizeSupported(tw, th) }
            val mc = MediaCodec.createByCodecName(info.name)
            try {
                mc.configure(format(info, caps, c, size.first, size.second), null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
                made = Triple(mc, c, size)
                Log.i(TAG, "$name: ${info.name} ${c.name} ${size.first}x${size.second} at ${spec.frameRate} fps, ${bitRate / 1000} kbps")
                break
            } catch (e: Exception) {
                lastError = e
                Log.w(TAG, "$name: ${info.name} refused the format: ${e.message}")
                mc.release()
            }
        }
        val (mc, c, size) = made ?: throw IllegalStateException("No video encoder could start", lastError)
        mediaCodec = mc
        codec = c
        width = size.first
        height = size.second
        inputSurface = mediaCodec.createInputSurface()
        mediaCodec.start()
        thread = Thread({ drain() }, "encoder-$name").apply { priority = Thread.MAX_PRIORITY; start() }
    }

    private fun format(info: MediaCodecInfo, caps: MediaCodecInfo.VideoCapabilities, codec: VideoCodec, width: Int, height: Int): MediaFormat =
        MediaFormat.createVideoFormat(codec.mime, width, height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, bitRate.coerceIn(caps.bitrateRange.lower, caps.bitrateRange.upper))
            setInteger(MediaFormat.KEY_FRAME_RATE, spec.frameRate)
            setFloat(MediaFormat.KEY_MAX_FPS_TO_ENCODER, spec.frameRate.toFloat())
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
            setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
            setInteger(MediaFormat.KEY_PRIORITY, 0) // real time
            spec.repeatFrameMicros?.let { setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, it) }
            val codecCaps = info.getCapabilitiesForType(codec.mime)
            if (Build.VERSION.SDK_INT >= 30 && codecCaps.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)) {
                setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            // H.264 High is sharper at the same bit rate; every decoder the Mac uses handles it.
            if (codec == VideoCodec.H264 && codecCaps.profileLevels.any { it.profile == MediaCodecInfo.CodecProfileLevel.AVCProfileHigh }) {
                setInteger(MediaFormat.KEY_PROFILE, MediaCodecInfo.CodecProfileLevel.AVCProfileHigh)
                setInteger(MediaFormat.KEY_LEVEL, codecCaps.profileLevels.filter { it.profile == MediaCodecInfo.CodecProfileLevel.AVCProfileHigh }.maxOf { it.level })
            }
        }

    /** The next frame is a keyframe. */
    fun requestKeyframe() {
        if (!running) return
        runCatching { mediaCodec.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) }) }
    }

    /** Config again, then a keyframe (a new connection, or the Mac asked). */
    fun resendConfig() {
        configPending = true
        requestKeyframe()
    }

    /** The network dropped a frame: keyframe next, and 20% less bit rate (at most every 0.5 s). */
    fun reportDrop() {
        requestKeyframe()
        lowerBitRate(500)
    }

    /** UDP loss from the Mac's feedback: above 2% lowers the bit rate. */
    fun reportLoss(percent: Double) {
        if (percent > 2) lowerBitRate(0)
    }

    @Synchronized
    private fun lowerBitRate(minIntervalMs: Long) {
        val now = System.currentTimeMillis()
        if (now - lastDrop < minIntervalMs) return
        lastDrop = now
        setBitRate(maxOf(spec.minBitRate, bitRate * 4 / 5))
    }

    @Synchronized
    private fun maybeRaiseBitRate() {
        val now = System.currentTimeMillis()
        if (bitRate >= spec.maxBitRate || now - lastDrop < 5_000 || now - lastRaise < 5_000) return
        lastRaise = now
        setBitRate(minOf(spec.maxBitRate, bitRate * 11 / 10))
    }

    private fun setBitRate(rate: Int) {
        if (rate == bitRate) return
        bitRate = rate
        runCatching { mediaCodec.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, rate) }) }
        Log.i(TAG, "$name: bit rate ${rate / 1000} kbps")
    }

    private fun drain() {
        val info = MediaCodec.BufferInfo()
        var bytes = ByteArray(256 * 1024)
        while (running) {
            val index = try { mediaCodec.dequeueOutputBuffer(info, 20_000) } catch (e: IllegalStateException) { break }
            if (index < 0) continue
            try {
                val buffer = mediaCodec.getOutputBuffer(index) ?: continue
                if (info.size > bytes.size) bytes = ByteArray(info.size * 2)
                buffer.position(info.offset)
                buffer.get(bytes, 0, info.size)
                val units = NalUnits.splitAnnexB(bytes, 0, info.size)
                val sets = NalUnits.parameterSets(units, codec)
                if (sets.isNotEmpty() && !sameSets(sets, currentSets)) { currentSets = sets; configPending = true }
                if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) continue
                val keyframe = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
                if (keyframe && configPending && currentSets.isNotEmpty()) {
                    configPending = false
                    onConfig(VideoConfig(width, height, currentSets, codec))
                }
                val avcc = NalUnits.frameAVCC(units, codec)
                if (avcc.isEmpty()) continue
                stats.add(MonoClock.nowMicros() - info.presentationTimeUs, avcc.size, bitRate)
                onFrame(VideoFrame(info.presentationTimeUs, keyframe, spec.orientation, avcc))
                maybeRaiseBitRate()
            } catch (e: Exception) {
                Log.w(TAG, "$name: output failed: ${e.message}")
            } finally {
                runCatching { mediaCodec.releaseOutputBuffer(index, false) }
            }
        }
    }

    fun release() {
        running = false
        runCatching { thread.join(500) }
        runCatching { mediaCodec.stop() }
        runCatching { mediaCodec.release() }
        runCatching { inputSurface.release() }
    }

    /** Frame rate, encode latency (capture to encoded) and bit rate, logged every 5 s (logcat tag VideoEncoder). */
    private class Stats(val name: String) {
        private var started = System.currentTimeMillis()
        private val latencies = ArrayList<Long>()
        private var bytes = 0L

        fun add(latencyMicros: Long, size: Int, target: Int) {
            latencies += latencyMicros
            bytes += size
            val elapsed = System.currentTimeMillis() - started
            if (elapsed < 5_000) return
            val sorted = latencies.sorted()
            fun pct(p: Double) = sorted[((sorted.size - 1) * p).roundToInt()] / 1000.0
            Log.i(TAG, "$name stats: %.1f fps, encode p50 %.1f ms p95 %.1f ms, %.2f Mbps sent (target %.1f)".format(
                latencies.size * 1000.0 / elapsed, pct(0.5), pct(0.95), bytes * 8.0 / elapsed / 1000, target / 1e6))
            latencies.clear(); bytes = 0; started = System.currentTimeMillis()
        }
    }

    companion object {
        private const val TAG = "VideoEncoder"

        private val VideoCodec.mime: String get() = if (this == VideoCodec.HEVC) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC

        private fun sameSets(a: List<ByteArray>, b: List<ByteArray>) = a.size == b.size && a.indices.all { a[it].contentEquals(b[it]) }

        /** Hardware encoders, HEVC ones first when preferred, then H.264; software H.264 last. */
        private fun candidates(preferHevc: Boolean): List<Pair<MediaCodecInfo, VideoCodec>> {
            val encoders = MediaCodecList(MediaCodecList.REGULAR_CODECS).codecInfos.filter { it.isEncoder }
            fun of(c: VideoCodec, hardware: Boolean) =
                encoders.filter { e -> e.isHardwareAccelerated == hardware && e.supportedTypes.any { it.equals(c.mime, true) } }.map { it to c }
            val order = if (preferHevc) listOf(VideoCodec.HEVC, VideoCodec.H264) else listOf(VideoCodec.H264)
            return order.flatMap { of(it, true) } + of(VideoCodec.H264, false)
        }

        /**
         * Scales so the long edge is at most `maxLongEdge`, keeps the aspect, rounds to the codec's alignment, and
         * steps down until the codec takes the size.
         */
        fun fitSize(w: Int, h: Int, maxLongEdge: Int, alignW: Int, alignH: Int, supported: (Int, Int) -> Boolean): Pair<Int, Int> {
            var scale = minOf(1.0, maxLongEdge.toDouble() / maxOf(w, h))
            val aw = maxOf(2, alignW)
            val ah = maxOf(2, alignH)
            repeat(20) {
                val tw = ((w * scale / aw).toInt() * aw).coerceAtLeast(aw)
                val th = ((h * scale / ah).toInt() * ah).coerceAtLeast(ah)
                if (supported(tw, th)) return tw to th
                scale *= 0.9
            }
            return ((w * scale).toInt() / 16 * 16) to ((h * scale).toInt() / 16 * 16)
        }
    }
}
