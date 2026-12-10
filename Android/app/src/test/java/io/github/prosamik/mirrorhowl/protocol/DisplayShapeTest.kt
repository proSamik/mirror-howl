package io.github.prosamik.mirrorhowl.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** The cutout and corners always come out for the upright (portrait) screen, whatever the rotation. */
class DisplayShapeTest {
    // A 720 x 1600 phone with a punch hole centred at the top: x 340..380, y 20..60.
    private val upright = listOf(0.4722, 0.0125, 0.0556, 0.025)

    @Test
    fun rectsTurnBackToPortrait() {
        assertEquals(upright, DisplayShape.naturalRect(340, 20, 380, 60, 720, 1600, 0))
        // ROTATION_90: the screen is 1600 x 720 and the hole is on the left edge.
        assertEquals(upright, DisplayShape.naturalRect(20, 340, 60, 380, 1600, 720, 1))
        // ROTATION_180: upside down, the hole at the bottom.
        assertEquals(upright, DisplayShape.naturalRect(340, 1540, 380, 1580, 720, 1600, 2))
        // ROTATION_270: the hole on the right edge.
        assertEquals(upright, DisplayShape.naturalRect(1540, 340, 1580, 380, 1600, 720, 3))
    }

    @Test
    fun cornersTurnBackToPortrait() {
        val tl = 1.0; val tr = 2.0; val br = 3.0; val bl = 4.0
        assertEquals(listOf(tl, tr, br, bl), DisplayShape.naturalCorners(listOf(tl, tr, br, bl), 0))
        // At ROTATION_90 the upright top-left corner is the screen's bottom-left.
        assertEquals(listOf(tl, tr, br, bl), DisplayShape.naturalCorners(listOf(tr, br, bl, tl), 1))
        assertEquals(listOf(tl, tr, br, bl), DisplayShape.naturalCorners(listOf(br, bl, tl, tr), 2))
        assertEquals(listOf(tl, tr, br, bl), DisplayShape.naturalCorners(listOf(bl, tl, tr, br), 3))
    }

    @Test
    fun svgPathFromApproximatedPoints() {
        // Two contours: a triangle, then (same fraction = jump) a line.
        val points = floatArrayOf(0f, 360f, 20f, 0.3f, 380f, 60f, 0.6f, 340f, 60f, 0.6f, 0f, 0f, 1f, 720f, 0f)
        assertEquals("M 0.5 0.0125 L 0.5278 0.0375 L 0.4722 0.0375 Z M 0.0 0.0 L 1.0 0.0 Z", DisplayShape.svgPath(points, 720, 1600, 0))
        assertNull(DisplayShape.svgPath(floatArrayOf(0f, 1f, 2f), 720, 1600, 0))
    }
}
