package io.github.prosamik.mirrorhowl.protocol

import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.serializer

/** Wire protocol version 1 (docs/protocol.md), plus the Android additions in docs/android.md. */
object MirrorProtocol {
    const val VERSION = 1
    /** NSD service type the Mac advertises (Bonjour `_devmirror._tcp`). */
    const val SERVICE_TYPE = "_devmirror._tcp"
    /** NSD service type an unpaired device advertises so a Mac can invite it (pairing by approval). */
    const val DEVICE_SERVICE_TYPE = "_mirrorhowl-dev._tcp"
    const val MAX_FRAME_LENGTH = 8 * 1024 * 1024
    const val MAX_FILE_SIZE = 2L * 1024 * 1024 * 1024
    const val FILE_CHUNK_SIZE = 256 * 1024
    /** The `authResult` feature that lets the phone send the Android control messages. */
    const val FEATURE_ANDROID_CONTROL = "androidControl"
    /** `hello` feature: this app reads `peerList` and `peerCredentials` (docs/file-sharing.md). */
    const val FEATURE_PEERS = "peers"
    /** `hello` and `authResult` feature: links and text (`shareItem`), like AirDrop. */
    const val FEATURE_ITEMS = "items"
    /** `hello` and `authResult` feature: the Mac holds what is sent to an away device (`PeerInfo.away`, `fileWait`). */
    const val FEATURE_HOLD = "hold"
    /** NSD service type a paired device advertises while it takes files directly from other paired devices. */
    const val PEER_SERVICE_TYPE = "_mirrorhowl-peer._tcp"
    /** The direct-sharing listener's port when it is free (as on iOS); else any. */
    const val PEER_PORT = 48302
}

/** Logical stream inside one TCP connection. */
enum class Channel(val id: Int) {
    CONTROL(0), SCREEN(1), CAMERA(2), FILE(3);

    companion object {
        fun of(id: Int): Channel? = entries.firstOrNull { it.id == id }
    }
}

/** Message types. 0x05 to 0x08 are pairing by approval; 0x60 to 0x67 are the Android additions (docs/android.md). */
enum class MessageType(val code: Int) {
    HELLO(0x01), PAIR_REQUEST(0x02), PAIR_RESULT(0x03), AUTH_RESULT(0x04),
    PAIR_APPROVAL_REQUEST(0x05), PAIR_CHALLENGE(0x06), PAIR_INVITE(0x07), PAIR_DECISION(0x08),
    VIDEO_CONFIG(0x10), VIDEO_FRAME(0x11),
    // Device sound for Mac recordings (Audio.kt): frames phone to Mac, command Mac to phone, status phone to Mac.
    AUDIO_FRAME(0x12), AUDIO_COMMAND(0x13), AUDIO_STATUS(0x14),
    DEVICE_INFO(0x20),
    PING(0x30), PONG(0x31),
    GOODBYE(0x40), STOP_BROADCAST(0x41), CAMERA_COMMAND(0x42), CAMERA_STATUS(0x43), REQUEST_KEYFRAME(0x44),
    CAMERA_CAPABILITIES(0x45), CAMERA_SETTINGS(0x46), CONNECTION_MODE(0x47), UDP_OFFER(0x48), UDP_READY(0x49),
    VIDEO_FEEDBACK(0x4A), EXTENSION_STATUS(0x4B), OPEN_BROADCAST_PICKER(0x4C), APP_STATE(0x4D),
    FILE_BEGIN(0x50), FILE_CHUNK(0x51), FILE_END(0x52), FILE_ACK(0x53), FILE_CANCEL(0x54),
    // Device-to-device files (docs/file-sharing.md): the Mac's peer list and credentials, then the direct link.
    PEER_LIST(0x55), PEER_CREDENTIALS(0x56), PEER_HELLO(0x57), PEER_HELLO_REPLY(0x58), PEER_AUTH(0x59), SEALED(0x5A), SHARE_ITEM(0x5B),
    // The Mac holds a file, link or text for an away device: wait (or go on); the broadcast extension's notice (iOS only).
    FILE_WAIT(0x5C), ITEM_WAITING(0x5D),
    // Android control (Mac to device unless noted).
    TOUCH(0x60), GESTURE(0x61), GLOBAL_ACTION(0x62), INPUT_TEXT(0x63), GET_UI_TREE(0x64),
    CONTROL_RESULT(0x65), UI_TREE(0x66), CONTROL_STATE(0x67);

    /** 0x60 to 0x67: a Mac that does not list [MirrorProtocol.FEATURE_ANDROID_CONTROL] closes the connection on them. */
    val isAndroidControl: Boolean get() = code in 0x60..0x67

    companion object {
        private val byCode = entries.associateBy { it.code }
        fun of(code: Int): MessageType? = byCode[code]
    }
}

class ProtocolException(message: String) : Exception(message)

/** JSON as the Mac reads it: optional fields left out when unset, unknown keys from newer Macs ignored. */
val WireJson = Json {
    explicitNulls = false
    encodeDefaults = true
    ignoreUnknownKeys = true
}

/** One message: u32 length (type + channel + payload), u8 type, u8 channel, payload. All big-endian. */
class Frame(val type: MessageType, val channel: Channel = Channel.CONTROL, val payload: ByteArray = ByteArray(0)) {
    fun encoded(): ByteArray {
        val w = ByteWriter(payload.size + 6)
        w.u32(payload.size + 2L)
        w.u8(type.code)
        w.u8(channel.id)
        w.bytes(payload)
        return w.toByteArray()
    }

    fun <T> decode(serializer: KSerializer<T>): T = WireJson.decodeFromString(serializer, payload.decodeToString())

    inline fun <reified T> decode(): T = decode(serializer<T>())

    override fun toString() = "Frame($type, $channel, ${payload.size} bytes)"

    companion object {
        fun <T> json(type: MessageType, serializer: KSerializer<T>, value: T, channel: Channel = Channel.CONTROL) =
            Frame(type, channel, WireJson.encodeToString(serializer, value).encodeToByteArray())

        inline fun <reified T> json(type: MessageType, value: T, channel: Channel = Channel.CONTROL) =
            json(type, serializer<T>(), value, channel)
    }
}

/** Splits a TCP byte stream into frames; keeps the leftover bytes for the next read. */
class FrameParser {
    private var buffer = ByteArray(64 * 1024)
    private var size = 0

    val pendingByteCount: Int get() = size

    /** Throws [ProtocolException] for a frame the protocol forbids (the connection must close). */
    fun append(data: ByteArray, offset: Int = 0, length: Int = data.size): List<Frame> {
        if (size + length > buffer.size) buffer = buffer.copyOf(maxOf(buffer.size * 2, size + length))
        System.arraycopy(data, offset, buffer, size, length)
        size += length
        val frames = ArrayList<Frame>()
        var start = 0
        while (size - start >= 4) {
            val len = ByteReader(buffer, start).u32()
            if (len > MirrorProtocol.MAX_FRAME_LENGTH) { size = 0; throw ProtocolException("Frame of $len bytes is larger than the limit.") }
            if (len < 2) { size = 0; throw ProtocolException("Frame is shorter than its header.") }
            if (size - start < 4 + len) break
            val typeByte = buffer[start + 4].toInt() and 0xFF
            val channelByte = buffer[start + 5].toInt() and 0xFF
            val payload = buffer.copyOfRange(start + 6, start + 4 + len.toInt())
            start += 4 + len.toInt()
            val type = MessageType.of(typeByte) ?: run { size = 0; throw ProtocolException("Unknown message type $typeByte.") }
            val channel = Channel.of(channelByte) ?: run { size = 0; throw ProtocolException("Unknown channel $channelByte.") }
            frames += Frame(type, channel, payload)
        }
        if (start > 0) {
            System.arraycopy(buffer, start, buffer, 0, size - start)
            size -= start
        }
        return frames
    }
}

/** Big-endian writer. */
class ByteWriter(capacity: Int = 64) {
    private var buf = ByteArray(maxOf(capacity, 8))
    var size = 0
        private set

    private fun ensure(n: Int) {
        if (size + n > buf.size) buf = buf.copyOf(maxOf(buf.size * 2, size + n))
    }

    fun u8(v: Int) = apply { ensure(1); buf[size++] = v.toByte() }
    fun u16(v: Int) = apply { u8(v ushr 8); u8(v) }
    fun u32(v: Long) = apply { for (s in 24 downTo 0 step 8) u8((v ushr s).toInt()) }
    fun u64(v: Long) = apply { for (s in 56 downTo 0 step 8) u8((v ushr s).toInt()) }
    fun f32(v: Float) = u32(v.toRawBits().toLong() and 0xFFFFFFFFL)
    fun bytes(b: ByteArray, off: Int = 0, len: Int = b.size) = apply {
        ensure(len); System.arraycopy(b, off, buf, size, len); size += len
    }

    fun toByteArray(): ByteArray = buf.copyOf(size)
}

/** Big-endian reader; throws [ProtocolException] when the data is cut short. */
class ByteReader(private val data: ByteArray, private var offset: Int = 0, private val end: Int = data.size) {
    val remaining: Int get() = end - offset

    private fun need(n: Int, what: String = "message") {
        if (n < 0 || offset + n > end) throw ProtocolException("The $what payload is cut short.")
    }

    fun u8(): Int { need(1); return data[offset++].toInt() and 0xFF }
    fun u16(): Int = (u8() shl 8) or u8()
    fun u32(): Long { need(4); var v = 0L; repeat(4) { v = (v shl 8) or (data[offset++].toLong() and 0xFF) }; return v }
    fun u64(): Long { need(8); var v = 0L; repeat(8) { v = (v shl 8) or (data[offset++].toLong() and 0xFF) }; return v }
    fun f32(): Float = Float.fromBits(u32().toInt())
    fun bytes(n: Int): ByteArray { need(n); return data.copyOfRange(offset, offset + n).also { offset += n } }
    fun rest(): ByteArray = bytes(remaining)
}
