package io.github.prosamik.mirrorhowl.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The same rules as the iOS broadcast extension (SampleHandler: 30 s once connected, 15 s before). */
class BroadcastReconnectTest {
    private val t0 = 1_000_000L

    /** Tries every 2 s from the loss at [t0]; the second of the last try that was allowed. */
    private fun lastTry(r: BroadcastReconnect): Int {
        var last = -1
        for (s in 0..60 step 2) if (r.lost(t0 + s * 1000L)) last = s else break
        return last
    }

    /** The Mac app restarted while sharing: keeps trying for 30 s, then gives up. */
    @Test
    fun keepsTryingFor30sOnceConnected() {
        val r = BroadcastReconnect()
        r.connected()
        assertEquals(28, lastTry(r))
        assertFalse(r.lost(t0 + 30_000))
    }

    /** Never reached the Mac: gives up after 15 s, as iOS does before its first connection. */
    @Test
    fun shorterBeforeTheFirstConnection() {
        val r = BroadcastReconnect()
        assertEquals(14, lastTry(r))
    }

    /** Connected again: the next drop gets the whole window, not what was left of the last one. */
    @Test
    fun aNewConnectionResetsTheWindow() {
        val r = BroadcastReconnect()
        r.connected()
        assertTrue(r.lost(t0))
        assertTrue(r.lost(t0 + 20_000))
        r.connected()
        assertNull(r.lostSince)
        assertTrue(r.lost(t0 + 100_000))
        assertTrue(r.lost(t0 + 128_000))
        assertFalse(r.lost(t0 + 131_000))
    }

    /** The Mac refused the phone (it forgot it): no retry. */
    @Test
    fun refusedEndsAtOnce() {
        val r = BroadcastReconnect()
        r.connected()
        assertFalse(r.lost(t0, refused = true))
    }
}
