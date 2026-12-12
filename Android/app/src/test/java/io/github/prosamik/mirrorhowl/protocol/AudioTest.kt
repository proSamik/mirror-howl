package io.github.prosamik.mirrorhowl.protocol

import org.junit.Assert.assertEquals
import org.junit.Test

class AudioTest {
    @Test
    fun audioFrameLayoutMatchesTheMac() {
        val pcm = hex("01000200feff")
        val f = AudioFrame(0x0102030405060708, 48_000, 2, pcm, offset = 2, length = 4)
        assertEquals("0102030405060708" + "0000bb80" + "02" + "00" + "0200feff", f.encoded().toHex())
        val frame = f.frame()
        assertEquals(MessageType.AUDIO_FRAME, frame.type)
        assertEquals(Channel.SCREEN, frame.channel)
    }

    @Test
    fun audioMessageCodesAndJson() {
        assertEquals(0x12, MessageType.AUDIO_FRAME.code)
        assertEquals(0x13, MessageType.AUDIO_COMMAND.code)
        assertEquals(0x14, MessageType.AUDIO_STATUS.code)
        assertEquals(AudioCommand(true), Frame(MessageType.AUDIO_COMMAND, payload = """{"on":true}""".encodeToByteArray()).decode<AudioCommand>())
        assertEquals("""{"on":false,"error":"x"}""".length, Frame.json(MessageType.AUDIO_STATUS, AudioStatus("x", false)).payload.size)
        assertEquals("""{"on":true}""", Frame.json(MessageType.AUDIO_STATUS, AudioStatus(on = true)).payload.decodeToString())
        // The permission code the Mac turns into "Allow sound in Mirror Howl on the phone".
        val missing = Frame.json(MessageType.AUDIO_STATUS, AudioStatus("x", false, AudioStatus.REASON_PERMISSION)).payload.decodeToString()
        assertEquals(true, missing.contains(""""reason":"permission""""))
    }

    @Test
    fun startTimeIsNowLessTheRun() {
        assertEquals(980_000L, AudioFrame.startMicros(1_000_000, 960, 48_000))
    }
}
