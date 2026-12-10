package io.github.prosamik.mirrorhowl.service

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.projection.MediaProjection
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import androidx.core.content.ContextCompat
import io.github.prosamik.mirrorhowl.net.MirrorConnection
import io.github.prosamik.mirrorhowl.protocol.Channel
import io.github.prosamik.mirrorhowl.protocol.ExtensionStatus
import io.github.prosamik.mirrorhowl.protocol.Frame
import io.github.prosamik.mirrorhowl.protocol.Goodbye
import io.github.prosamik.mirrorhowl.protocol.Hello
import io.github.prosamik.mirrorhowl.protocol.MessageType
import io.github.prosamik.mirrorhowl.protocol.VideoFeedback
import java.net.InetSocketAddress

/**
 * Shares the screen: MediaProjection mirrors the display into the encoder's input surface, and frames go to the Mac on
 * their own "broadcast" connection (channel 1), as the iOS broadcast extension does. Frames are always upright: when
 * the screen turns, the encoder restarts at the new size and the virtual display is resized onto it. The display draws
 * into a [SurfaceRenderer] that feeds the encoder, so a still screen still sends [STILL_FPS] frames a second and a
 * keyframe request is answered at once.
 */
class ScreenSharer(
    private val context: Context,
    private val projection: MediaProjection,
    hello: Hello,
    addresses: List<InetSocketAddress>,
    private val deviceId: String,
    /** Called once when sharing ends, with the reason in plain words. */
    private val onStopped: (String) -> Unit,
) : MirrorConnection.Listener {
    private val thread = HandlerThread("screen-sharer").apply { start() }
    private val handler = Handler(thread.looper)
    private val connection = MirrorConnection(MirrorConnection.Opening.Hello(hello), addresses, this)
    private var encoder: VideoEncoder? = null
    private var renderer: SurfaceRenderer? = null
    private var display: VirtualDisplay? = null
    private var geometry: ScreenGeometry? = null
    @Volatile private var stopped = false

    val transportLabel: String get() = connection.transportLabel

    private val displayListener = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(displayId: Int) {}
        override fun onDisplayRemoved(displayId: Int) {}
        override fun onDisplayChanged(displayId: Int) {
            if (displayId == android.view.Display.DEFAULT_DISPLAY) handler.post { screenChanged() }
        }
    }

    /** Screen off: tell the Mac (it shows a locked screen instead of a frozen picture). On: a fresh keyframe. */
    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(c: Context, intent: Intent) {
            val off = intent.action == Intent.ACTION_SCREEN_OFF
            connection.send(Frame.json(MessageType.EXTENSION_STATUS, ExtensionStatus(paused = off)))
            if (!off) keyframeNow()
        }
    }

    fun start() {
        projection.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() { stop("Sharing stopped on the phone.") }
        }, handler)
        context.getSystemService(DisplayManager::class.java).registerDisplayListener(displayListener, handler)
        val screenEvents = IntentFilter().apply { addAction(Intent.ACTION_SCREEN_OFF); addAction(Intent.ACTION_SCREEN_ON) }
        ContextCompat.registerReceiver(context, screenReceiver, screenEvents, ContextCompat.RECEIVER_NOT_EXPORTED)
        connection.start()
    }

    override fun onState(connection: MirrorConnection, state: MirrorConnection.State) {
        when (state) {
            MirrorConnection.State.Ready -> handler.post {
                sendDeviceInfo()
                // Shared while the screen is off (the Mac started it): say so now, the off event came before.
                if (!context.getSystemService(android.os.PowerManager::class.java).isInteractive) {
                    connection.send(Frame.json(MessageType.EXTENSION_STATUS, ExtensionStatus(paused = true)))
                }
                if (encoder == null) startPipeline() else keyframeNow()
            }
            is MirrorConnection.State.Failed -> stop(state.message)
            MirrorConnection.State.Closed -> stop("The connection to the Mac ended.")
            else -> {}
        }
    }

    override fun onFrame(connection: MirrorConnection, frame: Frame) {
        when (frame.type) {
            MessageType.REQUEST_KEYFRAME -> if (frame.channel == Channel.SCREEN) keyframeNow()
            MessageType.VIDEO_FEEDBACK -> runCatching { frame.decode<VideoFeedback>() }.getOrNull()
                ?.takeIf { it.channel == Channel.SCREEN.id }?.let { encoder?.reportLoss(it.lossPercent) }
            MessageType.STOP_BROADCAST -> stop(runCatching { frame.decode<Goodbye>().reason }.getOrDefault("Sharing was stopped from the Mac."))
            else -> {}
        }
    }

    /** Config and a keyframe now: the last picture is drawn again, so it does not wait for the screen to change. */
    private fun keyframeNow() {
        encoder?.resendConfig()
        renderer?.redraw()
    }

    private fun sendDeviceInfo() {
        val g = ScreenGeometry.read(context)
        connection.send(Frame.json(MessageType.DEVICE_INFO, ScreenGeometry.deviceInfo(context, deviceId, g)))
    }

    private fun makeEncoder(g: ScreenGeometry) = VideoEncoder(
        "screen", g.widthPx, g.heightPx, SCREEN_SPEC,
        onConfig = { connection.sendConfig(it.frame(Channel.SCREEN)) },
        onFrame = { f -> if (!connection.sendVideo(f.frame(Channel.SCREEN), f.isKeyframe, f.ptsMicros)) encoder?.reportDrop() },
    )

    private fun startPipeline() {
        if (stopped) return
        val g = ScreenGeometry.read(context)
        geometry = g
        try {
            val enc = makeEncoder(g)
            encoder = enc
            val r = SurfaceRenderer("screen").also { renderer = it }
            r.surfaceTexture.setDefaultBufferSize(enc.width, enc.height)
            r.setOutput(enc.inputSurface, enc.width, enc.height)
            r.repeatLastFrame(1000L / STILL_FPS)
            display = projection.createVirtualDisplay(
                "Mirror Howl", enc.width, enc.height, (g.density * 160).toInt(),
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, r.inputSurface, null, handler,
            )
        } catch (e: Exception) {
            Log.e(TAG, "could not start the screen encoder", e)
            stop("Could not start screen sharing: ${e.message}")
        }
    }

    /** Rotation or resolution change: new encoder at the new size, the same virtual display moved onto it. */
    private fun screenChanged() {
        val old = geometry ?: return
        val g = ScreenGeometry.read(context)
        if (g.widthPx == old.widthPx && g.heightPx == old.heightPx && g.rotation == old.rotation) return
        geometry = g
        sendDeviceInfo()
        if (g.widthPx == old.widthPx && g.heightPx == old.heightPx) return
        val vd = display ?: return
        val next = runCatching { makeEncoder(g) }.getOrElse { stop("Could not restart the screen encoder."); return }
        val previous = encoder
        encoder = next
        renderer?.let { r ->
            r.surfaceTexture.setDefaultBufferSize(next.width, next.height)
            r.setOutput(next.inputSurface, next.width, next.height)
        }
        vd.resize(next.width, next.height, (g.density * 160).toInt())
        previous?.release()
        Log.i(TAG, "screen now ${next.width}x${next.height} (rotation ${g.rotation})")
    }

    /** Ends sharing (idempotent): the Mac is told why, the consent ends with the projection. */
    fun stop(reason: String) {
        if (stopped) return
        stopped = true
        Log.i(TAG, "stop: $reason")
        handler.post {
            runCatching { context.unregisterReceiver(screenReceiver) }
            context.getSystemService(DisplayManager::class.java).unregisterDisplayListener(displayListener)
            display?.release(); display = null
            renderer?.setOutput(null, 0, 0)
            encoder?.release(); encoder = null
            renderer?.release(); renderer = null
            runCatching { projection.stop() }
            connection.close(reason)
            thread.quitSafely()
            onStopped(reason)
        }
    }

    companion object {
        private const val TAG = "ScreenSharer"
        /** Frames a second while nothing on the screen changes (the Mac wants at least 2). */
        const val STILL_FPS = 4

        /** Native resolution up to 1920 on the long edge, HEVC when possible, up to 60 fps, 8 Mbps adaptive 2 to 16. */
        val SCREEN_SPEC = VideoEncoder.Spec(
            maxLongEdge = 1920, frameRate = 60, bitRate = 8_000_000, minBitRate = 2_000_000, maxBitRate = 16_000_000,
            preferHevc = true, repeatFrameMicros = 100_000,
        )
    }
}
