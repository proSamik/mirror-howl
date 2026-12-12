package io.github.prosamik.mirrorhowl.protocol

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

/** Frame layout of docs/protocol.md: u32 length (type + channel + payload), u8 type, u8 channel, payload. */
class WireTest {
    @Test
    fun frameLayout() {
        val f = Frame(MessageType.PING, Channel.CONTROL, hex("0001020304050607"))
        assertEquals("0000000a" + "30" + "00" + "0001020304050607", f.encoded().toHex())
        assertEquals("00000002" + "44" + "02", Frame(MessageType.REQUEST_KEYFRAME, Channel.CAMERA).encoded().toHex())
    }

    @Test
    fun typeNumbersMatchTheProtocol() {
        val expected = mapOf(
            MessageType.HELLO to 0x01, MessageType.PAIR_REQUEST to 0x02, MessageType.PAIR_RESULT to 0x03, MessageType.AUTH_RESULT to 0x04,
            MessageType.PAIR_APPROVAL_REQUEST to 0x05, MessageType.PAIR_CHALLENGE to 0x06, MessageType.PAIR_INVITE to 0x07, MessageType.PAIR_DECISION to 0x08,
            MessageType.VIDEO_CONFIG to 0x10, MessageType.VIDEO_FRAME to 0x11,
            MessageType.AUDIO_FRAME to 0x12, MessageType.AUDIO_COMMAND to 0x13, MessageType.AUDIO_STATUS to 0x14, MessageType.DEVICE_INFO to 0x20,
            MessageType.PING to 0x30, MessageType.PONG to 0x31, MessageType.GOODBYE to 0x40, MessageType.STOP_BROADCAST to 0x41,
            MessageType.CAMERA_COMMAND to 0x42, MessageType.CAMERA_STATUS to 0x43, MessageType.REQUEST_KEYFRAME to 0x44,
            MessageType.CAMERA_CAPABILITIES to 0x45, MessageType.CAMERA_SETTINGS to 0x46, MessageType.CONNECTION_MODE to 0x47,
            MessageType.UDP_OFFER to 0x48, MessageType.UDP_READY to 0x49, MessageType.VIDEO_FEEDBACK to 0x4A,
            MessageType.EXTENSION_STATUS to 0x4B, MessageType.OPEN_BROADCAST_PICKER to 0x4C, MessageType.APP_STATE to 0x4D,
            MessageType.FILE_BEGIN to 0x50, MessageType.FILE_CHUNK to 0x51, MessageType.FILE_END to 0x52, MessageType.FILE_ACK to 0x53,
            MessageType.FILE_CANCEL to 0x54,
            MessageType.PEER_LIST to 0x55, MessageType.PEER_CREDENTIALS to 0x56, MessageType.PEER_HELLO to 0x57,
            MessageType.PEER_HELLO_REPLY to 0x58, MessageType.PEER_AUTH to 0x59, MessageType.SEALED to 0x5A, MessageType.SHARE_ITEM to 0x5B,
            MessageType.FILE_WAIT to 0x5C, MessageType.ITEM_WAITING to 0x5D,
            MessageType.TOUCH to 0x60, MessageType.GESTURE to 0x61, MessageType.GLOBAL_ACTION to 0x62, MessageType.INPUT_TEXT to 0x63,
            MessageType.GET_UI_TREE to 0x64, MessageType.CONTROL_RESULT to 0x65, MessageType.UI_TREE to 0x66, MessageType.CONTROL_STATE to 0x67,
        )
        assertEquals(MessageType.entries.size, expected.size)
        expected.forEach { (t, code) -> assertEquals(t.name, code, t.code) }
        assertEquals(listOf(0, 1, 2, 3), Channel.entries.map { it.id })
    }

    @Test
    fun parserSplitsAStreamAnyWay() {
        val a = Frame.json(MessageType.APP_STATE, AppState(true)).encoded()
        val b = Frame(MessageType.FILE_CHUNK, Channel.FILE, ByteArray(70_000) { it.toByte() }).encoded()
        val stream = a + b + a
        for (step in listOf(1, 3, 7, 4096, stream.size)) {
            val p = FrameParser()
            val frames = stream.toList().chunked(step).flatMap { p.append(it.toByteArray()) }
            assertEquals(3, frames.size)
            assertEquals(MessageType.FILE_CHUNK, frames[1].type)
            assertEquals(Channel.FILE, frames[1].channel)
            assertArrayEquals(b.copyOfRange(6, b.size), frames[1].payload)
            assertEquals(0, p.pendingByteCount)
        }
    }

    @Test
    fun parserRejectsWhatTheProtocolForbids() {
        assertThrows(ProtocolException::class.java) { FrameParser().append(hex("00800001 01 00")) } // 8 MiB + 1
        assertThrows(ProtocolException::class.java) { FrameParser().append(hex("00000001 01")) } // shorter than its header
        assertThrows(ProtocolException::class.java) { FrameParser().append(hex("00000002 7f 00")) } // unknown type
        assertThrows(ProtocolException::class.java) { FrameParser().append(hex("00000002 01 09")) } // unknown channel
        assertEquals(1, FrameParser().append(Frame(MessageType.VIDEO_FRAME, Channel.SCREEN, ByteArray(MirrorProtocol.MAX_FRAME_LENGTH - 2)).encoded()).size)
    }

    @Test
    fun pongEchoesThePingThenAddsTheDeviceClock() {
        val ping = hex("0000000000000102")
        assertEquals("0000000000000102" + "00000000000f4240", PingPayload.pong(ping, 1_000_000).toHex())
    }
}
