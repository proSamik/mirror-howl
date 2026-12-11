package io.github.prosamik.mirrorhowl.protocol

/**
 * Tells when the connection to the Mac is dead. The Mac pings every 2 s, so a trusted connection that hears nothing
 * for [limitMs] is gone (the Mac app quit or restarted without its goodbye reaching the phone, or the network
 * dropped); TCP alone can take hours to notice. A quick check ([startCheck], after the Mac's service came back on the
 * network) gives it [checkWindowMs] to answer a ping. Time the phone spent asleep does not count. Times are
 * milliseconds of a monotonic clock.
 */
class Liveness(now: Long, val limitMs: Long = 7_000, val checkWindowMs: Long = 2_500, val sleepGapMs: Long = 3_000) {
    var lastHeard = now
        private set
    var checkDeadline: Long? = null
        private set
    private var lastTick = now

    /** Bytes arrived from the Mac. */
    @Synchronized fun heard(now: Long) {
        lastHeard = now
        checkDeadline = null
    }

    /** Starts a quick check; false when one is already running. */
    @Synchronized fun startCheck(now: Long): Boolean {
        if (checkDeadline != null) return false
        checkDeadline = now + checkWindowMs
        return true
    }

    /** Called about every second. True when the connection is dead. */
    @Synchronized fun tick(now: Long): Boolean {
        if (now - lastTick > sleepGapMs) {
            lastHeard = now
            if (checkDeadline != null) checkDeadline = now + checkWindowMs
        }
        lastTick = now
        if (now - lastHeard > limitMs) return true
        checkDeadline?.let { if (now >= it) return true }
        return false
    }

    fun silenceSeconds(now: Long): Long = (now - lastHeard) / 1000
}
