package io.github.prosamik.mirrorhowl.service

import android.content.Context
import android.util.Log
import android.util.Range
import android.util.Size
import android.view.OrientationEventListener
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.FocusMeteringAction
import androidx.camera.core.Preview
import androidx.camera.core.SurfaceOrientedMeteringPointFactory
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleOwner
import io.github.prosamik.mirrorhowl.net.MirrorConnection
import io.github.prosamik.mirrorhowl.protocol.CameraCapabilities
import io.github.prosamik.mirrorhowl.protocol.CameraSettings
import io.github.prosamik.mirrorhowl.protocol.Channel
import kotlin.math.roundToInt

/**
 * The phone's camera as the Mac's webcam, on the camera channel of the app connection: 720p H.264 at 30 fps,
 * upright (rotated on the GPU), never mirrored. Lens, zoom, torch, focus point and exposure follow the Mac's
 * camera settings; everything else is reported as unsupported in [CameraCapabilities].
 */
class CameraStreamer(private val context: Context, private val owner: LifecycleOwner) {
    private val main = ContextCompat.getMainExecutor(context)
    private var provider: ProcessCameraProvider? = null
    private var camera: Camera? = null
    private var preview: Preview? = null
    private var renderer: SurfaceRenderer? = null
    @Volatile private var encoder: VideoEncoder? = null
    @Volatile private var connection: MirrorConnection? = null
    private var bufferSize = Size(1280, 720)
    var back = false
        private set
    val isOn: Boolean get() = camera != null

    // How the phone is held, from the accelerometer: the screen may be locked to portrait, or the app in the background.
    @Volatile private var deviceDegrees = 0
    @Volatile private var sensorDegrees = 90
    @Volatile private var cameraTransform = true
    private var encodedSize: Pair<Int, Int>? = null
    private val orientationListener = object : OrientationEventListener(context) {
        override fun onOrientationChanged(angle: Int) {
            val snapped = CameraOrientation.snap(angle, deviceDegrees)
            if (snapped == deviceDegrees) return
            deviceDegrees = snapped
            renderer?.handler?.post { orientationChanged() }
        }
    }

    /** Starts or switches the camera; calls back on the main thread with an error in plain words, or null. */
    fun start(back: Boolean, connection: MirrorConnection, done: (String?) -> Unit) {
        this.back = back
        this.connection = connection
        val future = ProcessCameraProvider.getInstance(context)
        future.addListener({
            val error = runCatching { bind(future.get()) }.exceptionOrNull()
            if (error != null) Log.e(TAG, "camera failed", error)
            done(error?.let { "The camera could not start: ${it.message}" })
        }, main)
    }

    private fun bind(p: ProcessCameraProvider) {
        provider = p
        val selector = if (back) CameraSelector.DEFAULT_BACK_CAMERA else CameraSelector.DEFAULT_FRONT_CAMERA
        if (!p.hasCamera(selector)) error("this phone has no ${if (back) "back" else "front"} camera")
        val r = renderer ?: SurfaceRenderer("camera").also { renderer = it }
        val pv = Preview.Builder()
            .setResolutionSelector(
                ResolutionSelector.Builder()
                    .setResolutionStrategy(ResolutionStrategy(Size(1280, 720), ResolutionStrategy.FALLBACK_RULE_CLOSEST_LOWER_THEN_HIGHER))
                    .build()
            )
            .setTargetFrameRate(Range(30, 30))
            .build()
        pv.setSurfaceProvider(r.handler::post) { request ->
            bufferSize = request.resolution
            r.surfaceTexture.setDefaultBufferSize(bufferSize.width, bufferSize.height)
            request.setTransformationInfoListener(r.handler::post) { info -> cameraTransform = info.hasCameraTransform(); orientationChanged() }
            request.provideSurface(r.inputSurface, r.handler::post) {}
        }
        p.unbindAll()
        encodedSize = null
        camera = p.bindToLifecycle(owner, selector, pv).also { sensorDegrees = it.cameraInfo.sensorRotationDegrees }
        preview = pv
        if (orientationListener.canDetectOrientation()) orientationListener.enable()
    }

    /**
     * Turns the frames upright for how the phone is held (on the GL thread). A new size (portrait and landscape) needs a
     * new encoder, which sends a new videoConfig and keyframe.
     */
    private fun orientationChanged() {
        val r = renderer ?: return
        val turn = CameraOrientation.turn(sensorDegrees, !back, deviceDegrees, cameraTransform)
        r.rotationDegrees = turn.rotationCw
        r.flip = turn.flip
        val size = CameraOrientation.outputSize(bufferSize.width, bufferSize.height, sensorDegrees, cameraTransform, turn)
        Log.i(TAG, "held at $deviceDegrees degrees: turn ${turn.rotationCw}, flip ${turn.flip}, ${size.first}x${size.second}")
        if (size == encodedSize) return
        encodedSize = size
        val (w, h) = size
        val next = VideoEncoder(
            "camera", w, h, CAMERA_SPEC,
            onConfig = { connection?.sendConfig(it.frame(Channel.CAMERA)) },
            onFrame = { f -> if (connection?.sendVideo(f.frame(Channel.CAMERA), f.isKeyframe, f.ptsMicros) == false) encoder?.requestKeyframe() },
        )
        val old = encoder
        encoder = next
        r.setOutput(next.inputSurface, next.width, next.height)
        old?.release()
    }

    fun stop() {
        orientationListener.disable()
        provider?.unbindAll()
        camera = null
        preview = null
        renderer?.setOutput(null, 0, 0)
        encoder?.release(); encoder = null
        renderer?.release(); renderer = null
        connection = null
    }

    fun resendConfig() { encoder?.resendConfig() }
    fun reportLoss(percent: Double) { encoder?.reportLoss(percent) }

    /** Applies what this camera supports from a Mac change, then reports the state. A lens change restarts. */
    fun apply(s: CameraSettings, done: (CameraCapabilities) -> Unit) {
        val wantBack = s.lens?.let { it != "front" }
        val c = connection
        if (wantBack != null && wantBack != back && c != null) {
            start(wantBack, c) { err -> applyControls(s); done(capabilities(err)) }
            return
        }
        applyControls(s)
        done(capabilities(null))
    }

    private fun applyControls(s: CameraSettings) {
        val cam = camera ?: return
        s.zoom?.let { cam.cameraControl.setZoomRatio(it.toFloat()) }
        s.torchLevel?.let { cam.cameraControl.enableTorch(it > 0) }
        s.exposureBias?.let { ev ->
            val state = cam.cameraInfo.exposureState
            val step = state.exposureCompensationStep.toDouble()
            if (state.isExposureCompensationSupported && step > 0) {
                val index = (ev / step).roundToInt().coerceIn(state.exposureCompensationRange.lower, state.exposureCompensationRange.upper)
                cam.cameraControl.setExposureCompensationIndex(index)
            }
        }
        (s.focusPoint ?: s.exposurePoint)?.let { p ->
            val point = SurfaceOrientedMeteringPointFactory(1f, 1f).createPoint(p.x.toFloat(), p.y.toFloat())
            cam.cameraControl.startFocusAndMetering(FocusMeteringAction.Builder(point).build())
        }
    }

    fun capabilities(error: String? = null): CameraCapabilities {
        val cam = camera ?: return CameraCapabilities(on = false, lenses = lenses(), lens = if (back) "backWide" else "front", error = error)
        val zoom = cam.cameraInfo.zoomState.value
        val exposure = cam.cameraInfo.exposureState
        val step = exposure.exposureCompensationStep.toDouble()
        val torch = cam.cameraInfo.torchState.value == androidx.camera.core.TorchState.ON
        return CameraCapabilities(
            on = true,
            lenses = lenses(),
            lens = if (back) "backWide" else "front",
            minZoom = (zoom?.minZoomRatio ?: 1f).toDouble(),
            maxZoom = (zoom?.maxZoomRatio ?: 1f).toDouble(),
            zoom = (zoom?.zoomRatio ?: 1f).toDouble(),
            focusPointSupported = true,
            exposurePointSupported = true,
            minExposureBias = exposure.exposureCompensationRange.lower * step,
            maxExposureBias = exposure.exposureCompensationRange.upper * step,
            exposureBias = exposure.exposureCompensationIndex * step,
            torchSupported = cam.cameraInfo.hasFlashUnit(),
            torchLevel = if (torch) 1.0 else 0.0,
            error = error,
        )
    }

    private fun lenses(): List<String> {
        val p = provider ?: return listOf("front", "backWide")
        return buildList {
            if (p.hasCamera(CameraSelector.DEFAULT_FRONT_CAMERA)) add("front")
            if (p.hasCamera(CameraSelector.DEFAULT_BACK_CAMERA)) add("backWide")
        }
    }

    companion object {
        private const val TAG = "CameraStreamer"
        /** 720p H.264 at 30 fps, 4 Mbps (2 to 6 with the network), like the iOS camera. */
        val CAMERA_SPEC = VideoEncoder.Spec(
            maxLongEdge = 1280, frameRate = 30, bitRate = 4_000_000, minBitRate = 2_000_000, maxBitRate = 6_000_000, preferHevc = false,
        )
    }
}
