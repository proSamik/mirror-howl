package io.github.prosamik.mirrorhowl.protocol

/**
 * The screen's shape for the Mac's device frame (docs/android.md, "Display shape"): the cutout and the corner radii,
 * always in the natural (portrait) orientation. Android reports them for the current rotation; these turn them back.
 * Rotation is Surface.ROTATION_* (0 to 3); width and height are the screen's size in pixels in that rotation.
 */
object DisplayShape {
    /** A point of the rotated screen in the natural orientation, as fractions 0 to 1 of the natural width and height. */
    fun naturalPoint(x: Double, y: Double, width: Int, height: Int, rotation: Int): Pair<Double, Double> {
        val w = width.toDouble()
        val h = height.toDouble()
        // Natural size: width and height swap at 90 and 270 degrees.
        val (nw, nh) = if (rotation % 2 == 1) h to w else w to h
        val (nx, ny) = when (rotation) {
            1 -> nw - y to x // ROTATION_90: the natural top is on the left
            2 -> nw - x to nh - y
            3 -> y to nh - x // ROTATION_270: the natural top is on the right
            else -> x to y
        }
        return round(nx / nw) to round(ny / nh)
    }

    /** A rectangle (left, top, right, bottom in pixels) as [x, y, w, h] fractions of the natural screen. */
    fun naturalRect(left: Int, top: Int, right: Int, bottom: Int, width: Int, height: Int, rotation: Int): List<Double> {
        val (x1, y1) = naturalPoint(left.toDouble(), top.toDouble(), width, height, rotation)
        val (x2, y2) = naturalPoint(right.toDouble(), bottom.toDouble(), width, height, rotation)
        return listOf(minOf(x1, x2), minOf(y1, y2), round(kotlin.math.abs(x2 - x1)), round(kotlin.math.abs(y2 - y1)))
    }

    /** Radii read as [topLeft, topRight, bottomRight, bottomLeft] of the rotated screen, in the natural corners' order. */
    fun naturalCorners(current: List<Double>, rotation: Int): List<Double> = List(4) { i -> current[(i - rotation).mod(4)] }

    /**
     * An SVG path ("M x y L x y … Z", fractions of the natural screen) from Path.approximate output: triples of
     * (fraction along the path, x, y). Two points with the same fraction are a jump to the next contour.
     */
    fun svgPath(approximated: FloatArray, width: Int, height: Int, rotation: Int): String? {
        if (approximated.size < 6) return null
        val out = StringBuilder()
        var lastFraction = Float.NaN
        for (i in approximated.indices step 3) {
            val fraction = approximated[i]
            val (x, y) = naturalPoint(approximated[i + 1].toDouble(), approximated[i + 2].toDouble(), width, height, rotation)
            val newContour = out.isEmpty() || fraction == lastFraction
            if (newContour && out.isNotEmpty()) out.append(" Z ")
            out.append(if (newContour) "M" else " L").append(' ').append(fmt(x)).append(' ').append(fmt(y))
            lastFraction = fraction
        }
        return out.append(" Z").toString()
    }

    private fun round(v: Double) = Math.round(v * 10_000) / 10_000.0
    private fun fmt(v: Double) = round(v).toString()
}
