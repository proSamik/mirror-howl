package io.github.prosamik.mirrorhowl.protocol

/**
 * Turns a [Gesture] into pieces the accessibility service can dispatch. Android moves each stroke at an even speed
 * over its duration, so a gesture with changing speed (hold, then move) becomes several segments, cut at every
 * point time of every stroke; a finger that goes on into the next segment is continued without lifting.
 */
object GesturePlan {
    const val MAX_DURATION_MS = 60_000L
    const val MAX_STROKES = 10

    data class Px(val x: Float, val y: Float)

    /** One finger in one segment, from `from` to `to`. */
    data class Piece(val stroke: Int, val from: Px, val to: Px, val continuesPrevious: Boolean, val willContinue: Boolean)

    data class Segment(val durationMs: Long, val pieces: List<Piece>)

    /**
     * Validates and plans. `scale` turns dp into pixels; points are clamped into the `widthPx` x `heightPx` screen.
     * Throws IllegalArgumentException with a plain sentence for a gesture that cannot run.
     */
    fun plan(g: Gesture, scale: Double, widthPx: Int, heightPx: Int): List<Segment> {
        require(g.strokes.isNotEmpty()) { "The gesture has no strokes." }
        require(g.strokes.size <= MAX_STROKES) { "A gesture can have at most $MAX_STROKES strokes." }
        for (s in g.strokes) {
            require(s.points.isNotEmpty()) { "A stroke has no points." }
            require(s.points.zipWithNext().all { (a, b) -> b.t >= a.t }) { "Point times must not go back." }
            require(s.points.first().t >= 0) { "Point times start at 0 or later." }
        }
        val end = g.strokes.maxOf { it.points.last().t }
        require(end <= MAX_DURATION_MS) { "A gesture can last at most 60 seconds." }

        fun px(p: GesturePoint) = Px(
            (p.x * scale).toFloat().coerceIn(0f, (widthPx - 1).toFloat()),
            (p.y * scale).toFloat().coerceIn(0f, (heightPx - 1).toFloat()),
        )

        // A stroke that is a single moment still needs a duration on Android: 50 ms, a normal tap.
        val strokes = g.strokes.map { s -> if (s.points.last().t == s.points.first().t) s.points + s.points.last().copy(t = s.points.last().t + 50) else s.points }
        val times = strokes.flatMap { pts -> pts.map { it.t } }.toSortedSet().toList()
        if (times.size < 2) return emptyList()

        val segments = ArrayList<Segment>()
        for ((a, b) in times.zipWithNext()) {
            val pieces = strokes.mapIndexedNotNull { i, pts ->
                if (pts.first().t > a || pts.last().t < b) return@mapIndexedNotNull null
                Piece(
                    stroke = i,
                    from = px(at(pts, a)), to = px(at(pts, b)),
                    continuesPrevious = pts.first().t < a,
                    willContinue = pts.last().t > b,
                )
            }
            if (pieces.isNotEmpty()) segments += Segment(b - a, pieces)
        }
        return segments
    }

    /** Where a stroke is at time `t` (linear between its points). */
    fun at(points: List<GesturePoint>, t: Long): GesturePoint {
        if (t <= points.first().t) return points.first()
        for ((p, q) in points.zipWithNext()) {
            if (t in p.t..q.t) {
                if (q.t == p.t) return q
                val f = (t - p.t).toDouble() / (q.t - p.t)
                return GesturePoint(t, p.x + (q.x - p.x) * f, p.y + (q.y - p.y) * f)
            }
        }
        return points.last()
    }

    // Shapes the Mac and agents use most, built on the same plan.
    fun tap(id: Long, x: Double, y: Double, durationMs: Long = 50) =
        Gesture(id, listOf(GestureStroke(listOf(GesturePoint(0, x, y), GesturePoint(durationMs, x, y)))))

    fun swipe(id: Long, x1: Double, y1: Double, x2: Double, y2: Double, durationMs: Long = 300) =
        Gesture(id, listOf(GestureStroke(listOf(GesturePoint(0, x1, y1), GesturePoint(durationMs, x2, y2)))))

    /** Long press, then move while still down (drag and drop, moving icons). */
    fun drag(id: Long, x1: Double, y1: Double, x2: Double, y2: Double, holdMs: Long = 600, moveMs: Long = 400) =
        Gesture(id, listOf(GestureStroke(listOf(GesturePoint(0, x1, y1), GesturePoint(holdMs, x1, y1), GesturePoint(holdMs + moveMs, x2, y2)))))
}
