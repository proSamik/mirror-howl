package io.github.prosamik.mirrorhowl.protocol

import java.security.MessageDigest
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * Video over UDP (docs/protocol.md, "Video over UDP"). Datagram: u8 magic 0xD7, u8 version 1, u8 channel,
 * u8 flags (bit 0 keyframe, bit 1 probe), u32 session id, u32 frame number, u16 fragment index, u16 fragment count,
 * u64 capture time (µs), payload, then HMAC-SHA256 over everything before it, cut to 16 bytes.
 */
object UdpVideo {
    const val MAX_DATAGRAM = 1200
    const val HEADER_SIZE = 24
    const val TAG_SIZE = 16
    const val MAX_PAYLOAD = MAX_DATAGRAM - HEADER_SIZE - TAG_SIZE
    private const val MAGIC = 0xD7

    fun hmac(key: ByteArray, data: ByteArray, length: Int = data.size): ByteArray =
        Mac.getInstance("HmacSHA256").run { init(SecretKeySpec(key, "HmacSHA256")); update(data, 0, length); doFinal() }

    /** HKDF-SHA256 (RFC 5869) with a 32-byte output, as CryptoKit's HKDF<SHA256>.deriveKey. */
    fun hkdf(ikm: ByteArray, salt: ByteArray, info: ByteArray, length: Int = 32): ByteArray {
        val prk = hmac(if (salt.isEmpty()) ByteArray(32) else salt, ikm)
        val out = ByteWriter(length)
        var t = ByteArray(0)
        var counter = 1
        while (out.size < length) {
            t = hmac(prk, t + info + byteArrayOf(counter.toByte()))
            out.bytes(t, 0, minOf(t.size, length - out.size))
            counter++
        }
        return out.toByteArray()
    }

    /** The signing key of one connection: bound to the pairing token, the Mac's salt, the device and its role. */
    fun key(token: String, salt: ByteArray, deviceId: String, role: String): ByteArray =
        hkdf(token.encodeToByteArray(), salt, "devmirror-udp-v1|$deviceId|$role".encodeToByteArray())

    fun seal(
        key: ByteArray, channel: Int, keyframe: Boolean, probe: Boolean, sessionId: Long, frameNumber: Long,
        index: Int, count: Int, captureMicros: Long, payload: ByteArray, payloadOffset: Int = 0, payloadLength: Int = payload.size,
    ): ByteArray {
        val w = ByteWriter(HEADER_SIZE + payloadLength + TAG_SIZE)
        w.u8(MAGIC).u8(1).u8(channel).u8((if (keyframe) 1 else 0) or (if (probe) 2 else 0))
        w.u32(sessionId).u32(frameNumber).u16(index).u16(count).u64(captureMicros)
        w.bytes(payload, payloadOffset, payloadLength)
        val body = w.toByteArray()
        return body + hmac(key, body).copyOf(TAG_SIZE)
    }

    data class Packet(
        val channel: Int, val keyframe: Boolean, val probe: Boolean, val sessionId: Long, val frameNumber: Long,
        val index: Int, val count: Int, val captureMicros: Long, val payload: ByteArray,
    )

    /** Checks the tag (constant time) and parses; null for anything not signed with `key`. */
    fun open(datagram: ByteArray, key: ByteArray): Packet? {
        if (datagram.size < HEADER_SIZE + TAG_SIZE || (datagram[0].toInt() and 0xFF) != MAGIC || datagram[1].toInt() != 1) return null
        val bodyLength = datagram.size - TAG_SIZE
        val expected = hmac(key, datagram, bodyLength).copyOf(TAG_SIZE)
        if (!MessageDigest.isEqual(expected, datagram.copyOfRange(bodyLength, datagram.size))) return null
        val r = ByteReader(datagram, 2, bodyLength)
        val channel = r.u8()
        val flags = r.u8()
        val p = Packet(channel, flags and 1 != 0, flags and 2 != 0, r.u32(), r.u32(), r.u16(), r.u16(), r.u64(), r.rest())
        return if (p.count > 0 && p.index < p.count) p else null
    }
}

/** Cuts encoded frames of one channel into signed datagrams. Frame numbers start at 1. */
class UdpPacketizer(val sessionId: Long, val channel: Int, private val key: ByteArray) {
    var nextFrame = 1L
        private set

    /** `bytes`: one encoded [Frame] (videoConfig or videoFrame), as on TCP. */
    fun packetize(bytes: ByteArray, keyframe: Boolean, captureMicros: Long): List<ByteArray> {
        val size = UdpVideo.MAX_PAYLOAD
        val count = maxOf(1, (bytes.size + size - 1) / size)
        if (count > 0xFFFF) return emptyList()
        val number = nextFrame
        nextFrame = (nextFrame + 1) and 0xFFFFFFFFL
        return List(count) { i ->
            val start = i * size
            UdpVideo.seal(key, channel, keyframe, false, sessionId, number, i, count, captureMicros, bytes, start, minOf(size, bytes.size - start))
        }
    }

    /** A tiny signed datagram that tells the Mac UDP gets through. */
    fun probe(nowMicros: Long): ByteArray =
        UdpVideo.seal(key, channel, false, true, sessionId, 0, 0, 1, nowMicros, ByteArray(0))
}
