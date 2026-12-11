package io.github.prosamik.mirrorhowl.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The same rules as the iOS app's Liveness (MirrorHowlKit). */
class LivenessTest {
    private val t0 = 1_000_000L

    private fun firstDead(l: Liveness, from: Int, to: Int): Int? {
        for (s in from..to) if (l.tick(t0 + s * 1000L)) return s
        return null
    }

    @Test
    fun pingsKeepItAlive() {
        val l = Liveness(t0)
        for (s in 1..60) {
            if (s % 2 == 0) l.heard(t0 + s * 1000L)
            assertFalse(l.tick(t0 + s * 1000L))
        }
    }

    /** The bug: after the Mac app restarted the phone said "Paired, connected" for good. Now 8 s of silence ends it. */
    @Test
    fun silenceEndsIt() {
        val l = Liveness(t0)
        assertEquals(8, firstDead(l, 1, 60))
    }

    @Test
    fun aQuickCheckIsFaster() {
        val l = Liveness(t0)
        assertFalse(l.tick(t0 + 1000))
        assertTrue(l.startCheck(t0 + 1000))
        assertFalse(l.startCheck(t0 + 1500))
        assertEquals(4, firstDead(l, 2, 10))
    }

    @Test
    fun anAnswerEndsTheCheck() {
        val l = Liveness(t0)
        assertTrue(l.startCheck(t0))
        l.heard(t0 + 200)
        assertNull(firstDead(l, 1, 6))
    }

    @Test
    fun sleepDoesNotCount() {
        val l = Liveness(t0)
        assertFalse(l.tick(t0 + 1000))
        assertFalse(l.tick(t0 + 300_000))
        assertEquals(308, firstDead(l, 301, 320))
    }
}
