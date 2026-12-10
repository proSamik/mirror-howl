package io.github.prosamik.mirrorhowl.service

import io.github.prosamik.mirrorhowl.service.CameraOrientation.Turn
import org.junit.Assert.assertEquals
import org.junit.Test

/** The camera stream follows how the phone is held: portrait upright, landscape turned, front never mirrored. */
class CameraOrientationTest {
    // A typical phone: back sensor at 90 degrees, front at 270, 1280 x 720 buffers.
    private fun size(front: Boolean, held: Int, transform: Boolean = true): Pair<Int, Int> {
        val sensor = if (front) 270 else 90
        return CameraOrientation.outputSize(1280, 720, sensor, transform, CameraOrientation.turn(sensor, front, held, transform))
    }

    @Test
    fun portraitWhenHeldUprightLandscapeWhenTurned() {
        for (front in listOf(false, true)) for (transform in listOf(true, false)) {
            assertEquals(720 to 1280, size(front, 0, transform))
            assertEquals(1280 to 720, size(front, 90, transform))
            assertEquals(720 to 1280, size(front, 180, transform))
            assertEquals(1280 to 720, size(front, 270, transform))
        }
    }

    @Test
    fun turnWithTheCameraTransform() {
        // Frames already upright for portrait: the back camera turns with the phone; the front one is un-mirrored and
        // turns the other way (its picture is the mirror image of the back camera's).
        assertEquals(Turn(0, false), CameraOrientation.turn(90, false, 0, true))
        assertEquals(Turn(90, false), CameraOrientation.turn(90, false, 90, true))
        assertEquals(Turn(270, false), CameraOrientation.turn(90, false, 270, true))
        assertEquals(Turn(0, true), CameraOrientation.turn(270, true, 0, true))
        assertEquals(Turn(270, true), CameraOrientation.turn(270, true, 90, true))
        assertEquals(Turn(90, true), CameraOrientation.turn(270, true, 270, true))
    }

    @Test
    fun turnRawSensorFrames() {
        // CameraCharacteristics.SENSOR_ORIENTATION: back (sensor + device), front (sensor - device), never mirrored.
        assertEquals(Turn(90, false), CameraOrientation.turn(90, false, 0, false))
        assertEquals(Turn(180, false), CameraOrientation.turn(90, false, 90, false))
        assertEquals(Turn(270, false), CameraOrientation.turn(270, true, 0, false))
        assertEquals(Turn(180, false), CameraOrientation.turn(270, true, 90, false))
        assertEquals(Turn(0, false), CameraOrientation.turn(270, true, 270, false))
    }

    @Test
    fun snapWithoutFlicker() {
        assertEquals(0, CameraOrientation.snap(10, 0))
        assertEquals(90, CameraOrientation.snap(80, 0))
        assertEquals(0, CameraOrientation.snap(50, 0)) // near the middle: stays
        assertEquals(90, CameraOrientation.snap(40, 90)) // and the other way
        assertEquals(0, CameraOrientation.snap(350, 0))
        assertEquals(270, CameraOrientation.snap(265, 0))
        assertEquals(180, CameraOrientation.snap(-1, 180)) // flat on the table: no change
    }
}
