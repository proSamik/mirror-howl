package io.github.prosamik.mirrorhowl.protocol

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test

class VideoTest {
    private val sps = hex("6764001fac")
    private val pps = hex("68ee3cb0")
    private val idr = hex("65888400ff")
    private val slice = hex("419a2200")

    @Test
    fun videoConfigLayout() {
        val c = VideoConfig(1280, 720, listOf(sps, pps), VideoCodec.H264)
        assertEquals("00000500" + "000002d0" + "02" + "0005" + "6764001fac" + "0004" + "68ee3cb0" + "00", c.encoded().toHex())
        val back = VideoConfig.decode(c.encoded())
        assertEquals(1280, back.width); assertEquals(2, back.parameterSets.size); assertEquals(VideoCodec.H264, back.codec)
        assertEquals(VideoCodec.HEVC, VideoConfig.decode(VideoConfig(8, 8, emptyList(), VideoCodec.HEVC).encoded()).codec)
        // Older configs without the codec byte read as H.264.
        assertEquals(VideoCodec.H264, VideoConfig.decode(hex("00000008 00000008 00")).codec)
    }

    @Test
    fun videoFrameLayout() {
        val f = VideoFrame(0x0102030405060708, true, 6, hex("0000000165"))
        assertEquals("0102030405060708" + "01" + "06" + "0000000165", f.encoded().toHex())
        assertEquals("00" + "01", VideoFrame(0, false, 1, ByteArray(0)).encoded().toHex().takeLast(4))
        val frame = f.frame(Channel.SCREEN)
        assertEquals(MessageType.VIDEO_FRAME, frame.type); assertEquals(Channel.SCREEN, frame.channel)
    }

    @Test
    fun annexBWithThreeAndFourByteStartCodes() {
        val annexB = hex("00000001") + sps + hex("000001") + pps + hex("00000001") + idr + hex("0000000001") + slice
        val units = NalUnits.splitAnnexB(annexB)
        assertEquals(4, units.size)
        assertArrayEquals(sps, units[0]); assertArrayEquals(pps, units[1]); assertArrayEquals(idr, units[2]); assertArrayEquals(slice, units[3])
    }

    @Test
    fun parameterSetsGoToTheConfigAndFramesBecomeAvcc() {
        val units = listOf(hex("09f0"), pps, sps, idr) // delimiter, sets out of order, picture
        assertEquals(listOf(sps.toHex(), pps.toHex()), NalUnits.parameterSets(units, VideoCodec.H264).map { it.toHex() })
        val avcc = NalUnits.frameAVCC(units, VideoCodec.H264)
        assertEquals("00000005" + idr.toHex(), avcc.toHex())
        assertEquals(listOf(idr.toHex()), NalUnits.splitAVCC(avcc).map { it.toHex() })
    }

    @Test
    fun hevcParameterSetsInVpsSpsPpsOrder() {
        val vps = hex("40010c01"); val hsps = hex("42010101"); val hpps = hex("4401c172"); val aud = hex("460150"); val hidr = hex("26018af0")
        val units = listOf(aud, hpps, hsps, vps, hidr)
        assertEquals(listOf(vps, hsps, hpps).map { it.toHex() }, NalUnits.parameterSets(units, VideoCodec.HEVC).map { it.toHex() })
        assertEquals("00000004" + hidr.toHex(), NalUnits.frameAVCC(units, VideoCodec.HEVC).toHex())
    }
}
