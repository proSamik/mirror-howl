package io.github.prosamik.mirrorhowl.service

/**
 * How to turn camera frames so the Mac gets the true picture upright for the way the phone is held (portrait held
 * upright, landscape turned), never mirrored, like the iOS camera. Pure math, tested on the JVM.
 */
object CameraOrientation {
    /** Turn the picture [rotationCw] degrees clockwise after mirroring it left to right when [flip]. */
    data class Turn(val rotationCw: Int, val flip: Boolean)

    /**
     * [deviceDegrees]: how the phone is held, from OrientationEventListener snapped to 0, 90, 180 or 270 (90: its left
     * side at the top). [cameraTransform]: the frames already carry the camera's own transform (SurfaceTexture, CameraX
     * hasCameraTransform), which turns them upright for the natural orientation and mirrors the front camera.
     */
    fun turn(sensorDegrees: Int, front: Boolean, deviceDegrees: Int, cameraTransform: Boolean): Turn = when {
        // Upright for natural portrait already: follow the phone; the front camera's mirror is undone first.
        cameraTransform && front -> Turn((360 - deviceDegrees) % 360, flip = true)
        cameraTransform -> Turn(deviceDegrees % 360, flip = false)
        // Raw sensor frames: the formula of CameraCharacteristics.SENSOR_ORIENTATION.
        front -> Turn((sensorDegrees - deviceDegrees + 360) % 360, flip = false)
        else -> Turn((sensorDegrees + deviceDegrees) % 360, flip = false)
    }

    /** The upright output size for a camera buffer of [bufferWidth] x [bufferHeight] (sensor orientation). */
    fun outputSize(bufferWidth: Int, bufferHeight: Int, sensorDegrees: Int, cameraTransform: Boolean, turn: Turn): Pair<Int, Int> {
        // With the camera transform the frame is already turned by the sensor orientation before ours.
        val quarterTurns = (if (cameraTransform) sensorDegrees / 90 else 0) + turn.rotationCw / 90
        return if (quarterTurns % 2 == 1) bufferHeight to bufferWidth else bufferWidth to bufferHeight
    }

    /**
     * OrientationEventListener's angle (0 to 359, or -1 lying flat) as 0, 90, 180 or 270, changing only well past the
     * middle between two (within 30 degrees of the new one), so holding the phone near 45 degrees does not flicker.
     */
    fun snap(angle: Int, current: Int): Int {
        if (angle < 0) return current
        val nearest = ((angle + 45) / 90 * 90) % 360
        val distance = minOf((angle - nearest + 360) % 360, (nearest - angle + 360) % 360)
        return if (nearest != current && distance > 30) current else nearest
    }
}
