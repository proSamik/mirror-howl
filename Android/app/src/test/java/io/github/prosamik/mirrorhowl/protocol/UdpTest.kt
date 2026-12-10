package io.github.prosamik.mirrorhowl.protocol

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class UdpTest {
    @Test
    fun hkdfMatchesRfc5869TestCase1() {
        val okm = UdpVideo.hkdf(hex("0b".repeat(22)), hex("000102030405060708090a0b0c"), hex("f0f1f2f3f4f5f6f7f8f9"), 42)
        assertEquals("3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865", okm.toHex())
    }

    // Vectors made with CryptoKit, the Mac's own HKDF and HMAC (see docs/android.md).
    private val salt = ByteArray(32) { it.toByte() }
    private val key = UdpVideo.key("0123456789abcdef", salt, "6F1C-DEVICE", "broadcast")

    @Test
    fun keyMatchesTheMac() {
        assertEquals("4852fddc68fa1a8f7abf0a0f3f4ee4ba76c2e3880dd82566a18c526d1845799d", key.toHex())
    }

    @Test
    fun datagramMatchesTheMac() {
        val d = UdpVideo.seal(key, channel = 1, keyframe = true, probe = false, sessionId = 42, frameNumber = 7, index = 1, count = 3,
            captureMicros = 1_000_000, payload = hex("aabbcc"))
        assertEquals("d70101010000002a000000070001000300000000000f4240aabbcc828cbaf6f24f8f600451623d788c0f3f", d.toHex())
        val p = UdpVideo.open(d, key)!!
        assertEquals(42L, p.sessionId); assertEquals(7L, p.frameNumber); assertEquals(1, p.index); assertEquals(3, p.count)
        assertTrue(p.keyframe); assertArrayEquals(hex("aabbcc"), p.payload)
    }

    @Test
    fun anythingNotSignedWithTheKeyIsDropped() {
        val d = UdpVideo.seal(key, 1, false, false, 1, 1, 0, 1, 0, hex("01"))
        d[d.size - 20] = (d[d.size - 20] + 1).toByte()
        assertNull(UdpVideo.open(d, key))
        assertNull(UdpVideo.open(UdpVideo.seal(ByteArray(32), 1, false, false, 1, 1, 0, 1, 0, hex("01")), key))
    }

    @Test
    fun packetizerCutsFramesIntoNumberedDatagrams() {
        val p = UdpPacketizer(9, 1, key)
        val frame = Frame(MessageType.VIDEO_FRAME, Channel.SCREEN, ByteArray(3000) { it.toByte() }).encoded()
        val grams = p.packetize(frame, keyframe = true, captureMicros = 5)
        assertEquals(3, grams.size) // 1160 payload bytes per datagram
        assertTrue(grams.all { it.size <= UdpVideo.MAX_DATAGRAM })
        val opened = grams.map { UdpVideo.open(it, key)!! }
        assertEquals(listOf(0, 1, 2), opened.map { it.index })
        assertTrue(opened.all { it.frameNumber == 1L && it.count == 3 && it.keyframe })
        assertArrayEquals(frame, opened.fold(ByteArray(0)) { acc, x -> acc + x.payload })
        assertEquals(2L, UdpVideo.open(p.packetize(ByteArray(1), false, 0).single(), key)!!.frameNumber)
        val probe = UdpVideo.open(UdpPacketizer(9, 0, key).probe(77), key)!!
        assertTrue(probe.probe); assertEquals(0, probe.channel); assertEquals(0, probe.payload.size)
    }
}
