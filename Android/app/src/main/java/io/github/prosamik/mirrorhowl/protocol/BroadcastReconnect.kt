package io.github.prosamik.mirrorhowl.protocol

/**
 * When screen sharing that lost the Mac tries again, and when it gives up: the same rules as the iOS broadcast
 * extension. The Mac app restarting or a Wi-Fi blip drops the connection; sharing keeps the screen capture and connects
 * again every [retryMs] for [windowMs] once it reached the Mac, or [firstWindowMs] before that. A refusal (the Mac forgot
 * the phone) and a stop someone asked for end it at once. Times are milliseconds of a monotonic clock.
 */
class BroadcastReconnect(val windowMs: Long = 30_000, val firstWindowMs: Long = 15_000, val retryMs: Long = 2_000) {
    var everConnected = false
        private set
    var lostSince: Long? = null
        private set

    /** The broadcast connection is ready: a later loss gets the full window again. */
    @Synchronized fun connected() {
        everConnected = true
        lostSince = null
    }

    /** The connection was lost (or a try failed) at [now]: true to try again in [retryMs], false to end sharing. */
    @Synchronized fun lost(now: Long, refused: Boolean = false): Boolean {
        if (refused) return false
        val since = lostSince ?: now.also { lostSince = it }
        return now - since < if (everConnected) windowMs else firstWindowMs
    }
}
