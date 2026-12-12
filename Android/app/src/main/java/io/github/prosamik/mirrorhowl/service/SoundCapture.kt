package io.github.prosamik.mirrorhowl.service

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.projection.MediaProjection
import android.util.Log
import androidx.core.content.ContextCompat
import io.github.prosamik.mirrorhowl.protocol.AudioFrame
import io.github.prosamik.mirrorhowl.protocol.MonoClock

/**
 * The phone's sound for the Mac (played live there, and in its recordings): Android's audio playback capture on the
 * screen-sharing projection
 * (Android 10+). Only apps that allow capture are heard (media, games and unknown usages; most music and video apps
 * allow it, some apps and calls never). Needs the microphone permission, which Android requires for any audio capture.
 * 48 kHz stereo 16-bit, sent in runs of 20 ms.
 */
class SoundCapture(private val context: Context, private val projection: MediaProjection, private val onFrame: (AudioFrame) -> Unit) {
    @Volatile private var record: AudioRecord? = null
    @Volatile private var thread: Thread? = null

    val isRunning: Boolean get() = record != null

    /** Starts; returns why it cannot, in plain words, or null when it runs. */
    fun start(): String? {
        if (record != null) return null
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            return PERMISSION_NEEDED
        }
        val format = AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT).setSampleRate(RATE)
            .setChannelMask(AudioFormat.CHANNEL_IN_STEREO).build()
        val config = AudioPlaybackCaptureConfiguration.Builder(projection)
            .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
            .addMatchingUsage(AudioAttributes.USAGE_GAME)
            .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
            .build()
        val min = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_STEREO, AudioFormat.ENCODING_PCM_16BIT)
        val r = try {
            AudioRecord.Builder().setAudioFormat(format).setBufferSizeInBytes(maxOf(min, CHUNK_BYTES * 8))
                .setAudioPlaybackCaptureConfig(config).build()
        } catch (e: SecurityException) {
            return PERMISSION_NEEDED
        } catch (e: Exception) {
            Log.w(TAG, "could not create the sound capture", e)
            return "The phone's sound could not be captured: ${e.message}"
        }
        if (r.state != AudioRecord.STATE_INITIALIZED) { r.release(); return "The phone's sound could not be captured." }
        try { r.startRecording() } catch (e: Exception) { r.release(); return "The phone's sound could not be captured: ${e.message}" }
        record = r
        thread = Thread({ readLoop(r) }, "sound-capture").apply { start() }
        Log.i(TAG, "sound capture on")
        return null
    }

    private fun readLoop(r: AudioRecord) {
        val buffer = ByteArray(CHUNK_BYTES)
        while (record === r) {
            val n = r.read(buffer, 0, buffer.size)
            if (n <= 0) { if (n < 0) break else continue }
            val frames = n / 4
            onFrame(AudioFrame(AudioFrame.startMicros(MonoClock.nowMicros(), frames, RATE), RATE, 2, buffer.copyOf(n)))
        }
    }

    fun stop() {
        val r = record ?: return
        record = null
        runCatching { r.stop() }
        thread?.join(500)
        thread = null
        r.release()
        Log.i(TAG, "sound capture off")
    }

    companion object {
        private const val TAG = "SoundCapture"
        const val RATE = 48_000
        /** 20 ms of 48 kHz stereo 16-bit. */
        const val CHUNK_BYTES = 960 * 4
        const val PERMISSION_NEEDED =
            "To hear the phone's sound on the Mac, open Mirror Howl on the phone and tap Allow Sound (Android needs the microphone permission for any sound capture)."
    }
}
