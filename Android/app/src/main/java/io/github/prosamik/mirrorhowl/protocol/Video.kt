package io.github.prosamik.mirrorhowl.protocol

enum class VideoCodec(val id: Int) { H264(0), HEVC(1) }

/**
 * `u32 width | u32 height | u8 count | count x (u16 length | parameter set) | u8 codec`.
 * Parameter sets have no start codes: H.264 SPS, PPS; HEVC VPS, SPS, PPS.
 */
class VideoConfig(val width: Int, val height: Int, val parameterSets: List<ByteArray>, val codec: VideoCodec) {
    fun encoded(): ByteArray {
        val w = ByteWriter(16 + parameterSets.sumOf { it.size + 2 })
        w.u32(width.toLong()).u32(height.toLong()).u8(parameterSets.size)
        for (set in parameterSets) w.u16(set.size).bytes(set)
        w.u8(codec.id)
        return w.toByteArray()
    }

    fun frame(channel: Channel) = Frame(MessageType.VIDEO_CONFIG, channel, encoded())

    companion object {
        fun decode(payload: ByteArray): VideoConfig {
            val r = ByteReader(payload)
            val w = r.u32().toInt()
            val h = r.u32().toInt()
            val sets = List(r.u8()) { r.bytes(r.u16()) }
            val codec = if (r.remaining > 0 && r.u8() == 1) VideoCodec.HEVC else VideoCodec.H264
            return VideoConfig(w, h, sets, codec)
        }
    }
}

/** `u64 pts (µs, device monotonic clock) | u8 flags (bit 0 keyframe) | u8 orientation | AVCC data`. */
class VideoFrame(val ptsMicros: Long, val isKeyframe: Boolean, val orientation: Int, val avcc: ByteArray) {
    fun encoded(): ByteArray =
        ByteWriter(avcc.size + 10).u64(ptsMicros).u8(if (isKeyframe) 1 else 0).u8(orientation).bytes(avcc).toByteArray()

    fun frame(channel: Channel) = Frame(MessageType.VIDEO_FRAME, channel, encoded())
}

/** MediaCodec writes Annex B (start codes); the protocol wants parameter sets apart and frames as AVCC. */
object NalUnits {
    /** NAL units of an Annex B buffer, without their 3 or 4 byte start codes. */
    fun splitAnnexB(data: ByteArray, offset: Int = 0, length: Int = data.size - offset): List<ByteArray> {
        val end = offset + length
        val starts = ArrayList<Pair<Int, Int>>() // (start code position, payload position)
        var i = offset
        while (i + 2 < end) {
            if (data[i].toInt() == 0 && data[i + 1].toInt() == 0) {
                if (data[i + 2].toInt() == 1) { starts += i to i + 3; i += 3; continue }
                if (i + 3 < end && data[i + 2].toInt() == 0 && data[i + 3].toInt() == 1) { starts += i to i + 4; i += 4; continue }
            }
            i++
        }
        if (starts.isEmpty()) return if (length > 0) listOf(data.copyOfRange(offset, end)) else emptyList()
        return starts.mapIndexed { n, (_, from) ->
            var to = if (n + 1 < starts.size) starts[n + 1].first else end
            while (to > from && data[to - 1].toInt() == 0 && n + 1 < starts.size) to-- // trailing zero bytes
            data.copyOfRange(from, to)
        }.filter { it.isNotEmpty() }
    }

    fun joinAVCC(units: List<ByteArray>): ByteArray {
        val w = ByteWriter(units.sumOf { it.size + 4 })
        for (u in units) w.u32(u.size.toLong()).bytes(u)
        return w.toByteArray()
    }

    fun splitAVCC(data: ByteArray): List<ByteArray> {
        val r = ByteReader(data)
        val out = ArrayList<ByteArray>()
        while (r.remaining >= 4) out += r.bytes(r.u32().toInt())
        return out
    }

    fun type(unit: ByteArray, codec: VideoCodec): Int =
        if (codec == VideoCodec.HEVC) (unit[0].toInt() ushr 1) and 0x3F else unit[0].toInt() and 0x1F

    /** Order of a parameter set in the config (H.264 SPS 7, PPS 8; HEVC VPS 32, SPS 33, PPS 34), or null for others. */
    private fun parameterSetRank(unit: ByteArray, codec: VideoCodec): Int? = when (codec) {
        VideoCodec.H264 -> when (type(unit, codec)) { 7 -> 0; 8 -> 1; else -> null }
        VideoCodec.HEVC -> when (type(unit, codec)) { 32 -> 0; 33 -> 1; 34 -> 2; else -> null }
    }

    /** Access unit delimiters carry nothing the decoder needs (H.264 9, HEVC 35). */
    private fun isDelimiter(unit: ByteArray, codec: VideoCodec) =
        type(unit, codec) == if (codec == VideoCodec.HEVC) 35 else 9

    /** The parameter sets among `units`, in protocol order (empty if none). */
    fun parameterSets(units: List<ByteArray>, codec: VideoCodec): List<ByteArray> =
        units.mapNotNull { u -> parameterSetRank(u, codec)?.let { it to u } }.sortedBy { it.first }.map { it.second }

    /** The picture's own NAL units as AVCC: parameter sets go in the config, delimiters are dropped. */
    fun frameAVCC(units: List<ByteArray>, codec: VideoCodec): ByteArray =
        joinAVCC(units.filter { parameterSetRank(it, codec) == null && !isDelimiter(it, codec) })
}
