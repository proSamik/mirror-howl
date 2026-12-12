package io.github.prosamik.mirrorhowl.protocol

import kotlinx.serialization.Serializable

// The phone's sound, played live on the Mac and in Mac recordings (docs/protocol.md, Device sound). The phone lists
// [FEATURE_DEVICE_AUDIO] in its broadcast Hello; only then does the Mac send AUDIO_COMMAND, and the phone sends
// AUDIO_FRAME only while it is on.

/** Hello feature: this connection can send the phone's sound when the Mac asks. */
const val FEATURE_DEVICE_AUDIO = "deviceAudio"

/** Mac to phone: start or stop sending the phone's sound. */
@Serializable
data class AudioCommand(val on: Boolean)

/**
 * Phone to Mac: sound on or off, with the reason in plain words when it could not start, and as a code in [reason]
 * ([REASON_PERMISSION]: the person has not allowed sound yet) so the Mac can show what to do.
 */
@Serializable
data class AudioStatus(val error: String? = null, val on: Boolean, val reason: String? = null) {
    companion object {
        const val REASON_PERMISSION = "permission"
    }
}

/**
 * Phone to Mac, binary, on the screen channel: u64 time of the first sample (µs, monotonic clock, as video frames),
 * u32 sample rate, u8 channels, u8 format (0: signed 16-bit little-endian, interleaved), then the samples.
 */
class AudioFrame(val ptsMicros: Long, val sampleRate: Int, val channels: Int, val samples: ByteArray, val offset: Int = 0, val length: Int = samples.size) {
    fun encoded(): ByteArray = ByteWriter(length + 14).u64(ptsMicros).u32(sampleRate.toLong()).u8(channels).u8(FORMAT_S16LE)
        .bytes(samples, offset, length).toByteArray()

    fun frame(): Frame = Frame(MessageType.AUDIO_FRAME, Channel.SCREEN, encoded())

    companion object {
        const val FORMAT_S16LE = 0

        /** Time of the first of `frames` samples that were just read: now, less their length. */
        fun startMicros(nowMicros: Long, frames: Int, sampleRate: Int): Long = nowMicros - frames * 1_000_000L / sampleRate
    }
}
