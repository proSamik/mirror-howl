package io.github.prosamik.mirrorhowl.net

import android.os.SystemClock
import android.util.Base64
import android.util.Log
import io.github.prosamik.mirrorhowl.protocol.AuthResult
import io.github.prosamik.mirrorhowl.protocol.Channel
import io.github.prosamik.mirrorhowl.protocol.ConnectionPreference
import io.github.prosamik.mirrorhowl.protocol.Frame
import io.github.prosamik.mirrorhowl.protocol.FrameParser
import io.github.prosamik.mirrorhowl.protocol.Goodbye
import io.github.prosamik.mirrorhowl.protocol.Hello
import io.github.prosamik.mirrorhowl.protocol.Liveness
import io.github.prosamik.mirrorhowl.protocol.MessageType
import io.github.prosamik.mirrorhowl.protocol.MirrorProtocol
import io.github.prosamik.mirrorhowl.protocol.MonoClock
import io.github.prosamik.mirrorhowl.protocol.PairApprovalRequest
import io.github.prosamik.mirrorhowl.protocol.PairRequest
import io.github.prosamik.mirrorhowl.protocol.PairResult
import io.github.prosamik.mirrorhowl.protocol.PingPayload
import io.github.prosamik.mirrorhowl.protocol.UdpOffer
import io.github.prosamik.mirrorhowl.protocol.UdpPacketizer
import io.github.prosamik.mirrorhowl.protocol.UdpVideo
import io.github.prosamik.mirrorhowl.protocol.VideoFeedback
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

private const val TAG = "MirrorConnection"

/**
 * One TCP connection to the Mac (docs/protocol.md). The app opens one with role "app" (pairing, device info, camera,
 * files, control) and one with role "broadcast" while the screen is shared, as the iOS app and its extension do.
 *
 * Flow: connect (6 s timeout per address), send `hello`, `pairRequest` or `pairApprovalRequest`, wait for `authResult` /
 * `pairResult`, then
 * frames both ways. Writes go through one writer thread; video is dropped, never queued, when more than 3 MB wait.
 * After the hello the Mac may offer UDP for video; signed probes go out until it answers `udpReady`.
 */
class MirrorConnection(
    private val opening: Opening,
    private val addresses: List<InetSocketAddress>,
    private val listener: Listener,
) {
    sealed interface Opening {
        data class Hello(val hello: io.github.prosamik.mirrorhowl.protocol.Hello) : Opening
        data class Pair(val request: PairRequest) : Opening
        /** Pairing by approval: the Mac answers `pairChallenge` (to [Listener.onFrame]), then `pairResult` once its user decides. */
        data class Approval(val request: PairApprovalRequest) : Opening
    }

    sealed interface State {
        data object Connecting : State
        data object Ready : State
        /** Could not connect or was refused; `refused` means the Mac said no (wrong code, forgotten device). */
        data class Failed(val message: String, val refused: Boolean = false) : State
        data object Closed : State
    }

    interface Listener {
        fun onState(connection: MirrorConnection, state: State) {}
        /** Pairing answer, before the state turns Ready, so the token can be stored first. */
        fun onPairResult(connection: MirrorConnection, result: PairResult, remote: InetSocketAddress) {}
        /** Every other frame from the Mac, on the reader thread. */
        fun onFrame(connection: MirrorConnection, frame: Frame) {}
    }

    private class Outgoing(val bytes: ByteArray, val done: ((IOException?) -> Unit)?)

    private val closed = AtomicBoolean(false)
    private val pendingBytes = AtomicLong(0)
    private val queue = LinkedBlockingQueue<Outgoing>()
    private val timers: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { Thread(it, "mirror-timer") }
    private val udpSender = Executors.newSingleThreadExecutor { Thread(it, "mirror-udp").apply { priority = Thread.MAX_PRIORITY } }
    @Volatile private var socket: Socket? = null
    @Volatile var state: State = State.Connecting
        private set
    @Volatile var remote: InetSocketAddress? = null
        private set
    @Volatile var macName: String? = null
        private set
    /** The Mac's `authResult` features; Android control messages go out only with "androidControl". */
    @Volatile var features: List<String> = emptyList()
        private set
    @Volatile private var learnedToken: String? = null
    /** The Mac is asking its user (pairing by approval, up to a minute): the 8 s answer timeout does not apply. */
    @Volatile private var waitingForUser = false
    /** Once trusted: closed when the Mac stays silent (it pings every 2 s), see [Liveness]. */
    private val liveness = Liveness(SystemClock.elapsedRealtime())
    @Volatile private var watchdog: java.util.concurrent.ScheduledFuture<*>? = null

    // UDP video, offered by the Mac after the hello.
    @Volatile private var udp: DatagramSocket? = null
    @Volatile private var udpKey: ByteArray? = null
    @Volatile private var udpTimer: java.util.concurrent.ScheduledFuture<*>? = null
    @Volatile private var udpSessionId = 0L
    @Volatile var udpActive = false
        private set
    private val packetizers = HashMap<Int, UdpPacketizer>()
    private var udpStartedAt = 0L
    @Volatile private var lastFeedbackAt = 0L
    private val sentSinceFeedback = AtomicLong(0)
    @Volatile private var silentFeedbacks = 0

    val isReady: Boolean get() = state == State.Ready
    val transportLabel: String get() = if (udpActive) "UDP" else "TCP"

    private fun setState(s: State) {
        if (state == s) return
        state = s
        Log.i(TAG, "${role()}: $s")
        if (s == State.Ready) startWatchdog()
        listener.onState(this, s)
    }

    private fun startWatchdog() {
        if (watchdog != null || closed.get()) return
        liveness.heard(SystemClock.elapsedRealtime())
        watchdog = runCatching { timers.scheduleWithFixedDelay({ watchdogTick() }, 1, 1, TimeUnit.SECONDS) }.getOrNull()
    }

    private fun watchdogTick() {
        val now = SystemClock.elapsedRealtime()
        if (!liveness.tick(now) || closed.get() || !isReady) return
        Log.i(TAG, "${role()}: nothing from the Mac for ${liveness.silenceSeconds(now)} s; the connection is dead")
        shutdown()
        setState(State.Closed)
    }

    /** Checks now that the Mac still answers (its service just came back, so it may have restarted): a ping, and the
     *  connection is closed if nothing arrives within 2.5 s. */
    fun checkAlive() {
        if (!isReady || closed.get() || !liveness.startCheck(SystemClock.elapsedRealtime())) return
        Log.i(TAG, "${role()}: checking that the Mac still answers")
        send(Frame(MessageType.PING, Channel.CONTROL, PingPayload.ping(MonoClock.nowMicros())))
    }

    private fun role() = when (opening) {
        is Opening.Hello -> opening.hello.role
        is Opening.Pair, is Opening.Approval -> "pairing"
    }

    fun start() {
        Thread({ connectLoop() }, "mirror-connect-${role()}").start()
    }

    private fun connectLoop() {
        var lastError = "Could not find the Mac on this network."
        for (given in addresses) {
            if (closed.get()) return
            try {
                val address = if (given.isUnresolved) InetSocketAddress(given.hostString, given.port) else given
                val s = Socket()
                s.tcpNoDelay = true // every frame goes out at once
                s.keepAlive = true
                s.trafficClass = 0x88 // DSCP AF41, interactive video
                s.sendBufferSize = 512 * 1024
                s.connect(address, 6_000)
                socket = s
                remote = InetSocketAddress(s.inetAddress, s.port)
                Log.i(TAG, "${role()}: connected to $address")
                Thread({ writeLoop(s) }, "mirror-write-${role()}").apply { priority = Thread.MAX_PRIORITY }.start()
                sendNow(
                    when (opening) {
                        is Opening.Hello -> Frame.json(MessageType.HELLO, opening.hello)
                        is Opening.Pair -> Frame.json(MessageType.PAIR_REQUEST, opening.request)
                        is Opening.Approval -> Frame.json(MessageType.PAIR_APPROVAL_REQUEST, opening.request)
                    }
                )
                // No answer to the hello in 8 s: give up on this connection.
                timers.schedule({ if (!isReady && !waitingForUser && socket === s && !closed.get()) fail("The Mac did not answer.", s) }, 8, TimeUnit.SECONDS)
                readLoop(s)
                return
            } catch (e: IOException) {
                lastError = e.message ?: lastError
                Log.i(TAG, "${role()}: $given failed: $lastError")
            }
        }
        if (!closed.get()) setState(State.Failed("Could not reach the Mac. Check that it is on and on the same Wi-Fi."))
    }

    private fun readLoop(s: Socket) {
        val parser = FrameParser()
        val buf = ByteArray(256 * 1024)
        try {
            val input = s.getInputStream()
            while (!closed.get()) {
                val n = input.read(buf)
                if (n < 0) break
                if (n > 0) liveness.heard(SystemClock.elapsedRealtime())
                for (frame in parser.append(buf, 0, n)) handle(frame, s)
            }
        } catch (e: Exception) {
            if (!closed.get()) Log.i(TAG, "${role()}: read ended: ${e.message}")
        }
        if (!closed.get()) {
            val wasReady = isReady
            shutdown()
            setState(if (wasReady) State.Closed else State.Failed("The Mac closed the connection."))
        }
    }

    private fun handle(frame: Frame, s: Socket) {
        when (frame.type) {
            MessageType.AUTH_RESULT -> {
                val r = runCatching { frame.decode<AuthResult>() }.getOrNull()
                if (r?.ok == true) {
                    macName = r.macName
                    features = r.features.orEmpty()
                    setState(State.Ready)
                } else {
                    fail(r?.error ?: "The Mac refused this device. Pair it again.", s, refused = true)
                }
            }
            MessageType.PAIR_RESULT -> {
                val r = runCatching { frame.decode<PairResult>() }.getOrElse { PairResult(ok = false, error = "Bad answer from the Mac.") }
                learnedToken = r.token
                remote?.let { listener.onPairResult(this, r, it) }
                if (r.ok) {
                    macName = r.macName
                    setState(State.Ready)
                } else {
                    fail(r.error ?: "Pairing failed.", s, refused = true)
                }
            }
            MessageType.PAIR_CHALLENGE -> { waitingForUser = true; listener.onFrame(this, frame) }
            // Echo plus this device's clock, so the Mac can measure glass-to-glass latency.
            MessageType.PING -> send(Frame(MessageType.PONG, Channel.CONTROL, PingPayload.pong(frame.payload, MonoClock.nowMicros())))
            MessageType.UDP_OFFER -> runCatching { frame.decode<UdpOffer>() }.getOrNull()?.let { startUdp(it) }
            MessageType.UDP_READY -> udpReady()
            MessageType.VIDEO_FEEDBACK -> {
                runCatching { frame.decode<VideoFeedback>() }.getOrNull()?.let { feedback(it) }
                listener.onFrame(this, frame)
            }
            MessageType.CONNECTION_MODE -> Log.i(TAG, "connection setting: ${runCatching { frame.decode<ConnectionPreference>().mode }.getOrNull()}")
            MessageType.GOODBYE -> {
                val reason = runCatching { frame.decode<Goodbye>().reason }.getOrDefault("The Mac closed the connection.")
                fail(reason, s, refused = reason.contains("forgot", ignoreCase = true))
            }
            else -> listener.onFrame(this, frame)
        }
    }

    private fun fail(message: String, s: Socket, refused: Boolean = false) {
        if (socket !== s || closed.get()) return
        shutdown()
        setState(State.Failed(message, refused))
    }

    // MARK: Sending

    private fun writeLoop(s: Socket) {
        try {
            val out = s.getOutputStream()
            while (!closed.get()) {
                val item = queue.poll(1, TimeUnit.SECONDS) ?: continue
                try {
                    out.write(item.bytes)
                    item.done?.invoke(null)
                } catch (e: IOException) {
                    item.done?.invoke(e)
                    throw e
                } finally {
                    pendingBytes.addAndGet(-item.bytes.size.toLong())
                }
            }
        } catch (_: Exception) {
        }
        // Anyone still waiting learns the connection is gone.
        while (true) {
            val item = queue.poll() ?: break
            pendingBytes.addAndGet(-item.bytes.size.toLong())
            item.done?.invoke(IOException("Not connected to the Mac."))
        }
    }

    private fun sendNow(frame: Frame, done: ((IOException?) -> Unit)? = null) {
        if (closed.get() || socket == null) { done?.invoke(IOException("Not connected to the Mac.")); return }
        // An older Mac closes the connection on a type it does not know: leave Android control out for it.
        if (frame.type.isAndroidControl && MirrorProtocol.FEATURE_ANDROID_CONTROL !in features) { done?.invoke(null); return }
        val bytes = frame.encoded()
        pendingBytes.addAndGet(bytes.size.toLong())
        queue.put(Outgoing(bytes, done))
    }

    /** A control frame: always queued. */
    fun send(frame: Frame) = sendNow(frame)

    /** Sends and blocks until the bytes went to the network (file chunks: memory stays flat). */
    fun sendAndWait(frame: Frame) {
        if (!isReady) throw IOException("Not connected to the Mac.")
        val latch = java.util.concurrent.CountDownLatch(1)
        var error: IOException? = null
        sendNow(frame) { error = it; latch.countDown() }
        latch.await()
        error?.let { throw it }
    }

    /**
     * A video frame unless the network is behind: false when dropped, so the caller asks the encoder for a keyframe.
     * Over UDP it is never queued; losses come back as feedback and keyframe requests.
     */
    fun sendVideo(frame: Frame, isKeyframe: Boolean, captureMicros: Long): Boolean {
        if (!isReady) return false
        if (udpActive) { udpSender.execute { sendUdp(frame, isKeyframe, captureMicros) }; return true }
        val pending = pendingBytes.get()
        if (pending > MAX_PENDING && !isKeyframe) return false
        if (pending > MAX_PENDING * 2) return false
        sendNow(frame)
        return true
    }

    /** A run of sound: over TCP (small, in order), dropped when the network is behind (silence beats lagging sound). */
    fun sendAudio(frame: Frame): Boolean {
        // At most about a third of a second waiting: more would play late on the Mac.
        if (!isReady || pendingBytes.get() > MAX_PENDING_AUDIO) return false
        sendNow(frame)
        return true
    }

    /** A video config: always over TCP, and over UDP too while video goes there, so it arrives with its keyframe. */
    fun sendConfig(frame: Frame) {
        sendNow(frame)
        if (udpActive) udpSender.execute { sendUdp(frame, true, MonoClock.nowMicros()) }
    }

    fun close(reason: String = "Stopped on the device.") {
        if (isReady) {
            val s = socket
            sendNow(Frame.json(MessageType.GOODBYE, Goodbye(reason))) { runCatching { s?.close() } }
            timers.schedule({ shutdown() }, 500, TimeUnit.MILLISECONDS)
            closed.set(true)
        } else {
            shutdown()
        }
        setState(State.Closed)
    }

    private fun shutdown() {
        closed.set(true)
        stopUdp()
        runCatching { socket?.close() }
        timers.shutdown()
        udpSender.shutdown()
    }

    // MARK: UDP video

    private fun identity(): Triple<String, String, String>? = when (opening) {
        is Opening.Hello -> Triple(opening.hello.token, opening.hello.deviceId, opening.hello.role)
        is Opening.Pair -> learnedToken?.let { Triple(it, opening.request.deviceId, "app") }
        is Opening.Approval -> learnedToken?.let { Triple(it, opening.request.deviceId, "app") }
    }

    /** Opens UDP to the Mac's address and sends signed probes every 200 ms until it confirms. Nothing in 3 s: TCP. */
    private fun startUdp(offer: UdpOffer) {
        stopUdp()
        val host = remote?.address
        val id = identity()
        val salt = runCatching { Base64.decode(offer.salt, Base64.DEFAULT) }.getOrNull()
        if (host == null || id == null || salt == null) { Log.i(TAG, "UDP offer not usable; video stays on TCP"); return }
        val key = UdpVideo.key(id.first, salt, id.second, id.third)
        try {
            val u = DatagramSocket()
            u.trafficClass = 0x88
            u.sendBufferSize = 1 shl 20
            u.connect(InetSocketAddress(host, offer.port))
            udp = u
        } catch (e: IOException) {
            Log.i(TAG, "UDP failed: ${e.message}; video on TCP"); return
        }
        udpKey = key
        udpSessionId = offer.sessionId
        synchronized(packetizers) { packetizers.clear() }
        udpStartedAt = System.currentTimeMillis()
        Log.i(TAG, "${role()}: trying UDP video to port ${offer.port}")
        val socketAtStart = udp
        udpTimer = timers.scheduleWithFixedDelay({ udpTick(socketAtStart) }, 50, 200, TimeUnit.MILLISECONDS)
    }

    private fun udpTick(expected: DatagramSocket?) {
        val u = udp ?: return
        if (u !== expected) return
        val key = udpKey ?: return
        if (!udpActive) {
            if (System.currentTimeMillis() - udpStartedAt > 3_000) {
                Log.i(TAG, "UDP did not get through in 3 s; video stays on TCP")
                stopUdp(); return
            }
            val probe = UdpPacketizer(udpSessionId, 0, key).probe(MonoClock.nowMicros())
            udpSender.execute { runCatching { u.send(DatagramPacket(probe, probe.size)) } }
            return
        }
        // Sending, but no feedback for 2.5 s: UDP stopped getting through.
        if (sentSinceFeedback.get() > 0 && System.currentTimeMillis() - lastFeedbackAt > 2_500) {
            Log.i(TAG, "no UDP feedback for 2.5 s; video back on TCP")
            fallBackToTcp()
        }
    }

    private fun udpReady() {
        if (udp == null || udpActive) return
        lastFeedbackAt = System.currentTimeMillis()
        sentSinceFeedback.set(0)
        silentFeedbacks = 0
        udpActive = true
        Log.i(TAG, "${role()}: video over UDP")
        askForKeyframes() // a clean start on the new transport
    }

    private fun feedback(fb: VideoFeedback) {
        if (!udpActive) return
        if (fb.received == 0 && sentSinceFeedback.get() > 0) {
            if (++silentFeedbacks >= 2) { Log.i(TAG, "the Mac gets no UDP video; back on TCP"); fallBackToTcp(); return }
        } else {
            silentFeedbacks = 0
        }
        lastFeedbackAt = System.currentTimeMillis()
        sentSinceFeedback.set(0)
    }

    private fun sendUdp(frame: Frame, keyframe: Boolean, captureMicros: Long) {
        val u = udp
        val key = udpKey
        if (u == null || key == null || !udpActive) {
            if (frame.type == MessageType.VIDEO_FRAME) sendNow(frame) // UDP just stopped: TCP
            return
        }
        val p = synchronized(packetizers) { packetizers.getOrPut(frame.channel.id) { UdpPacketizer(udpSessionId, frame.channel.id, key) } }
        val grams = p.packetize(frame.encoded(), keyframe, captureMicros)
        try {
            for (g in grams) u.send(DatagramPacket(g, g.size))
            sentSinceFeedback.addAndGet(grams.size.toLong())
        } catch (e: IOException) {
            Log.i(TAG, "UDP send failed: ${e.message}")
        }
    }

    private fun fallBackToTcp() {
        val was = udpActive
        stopUdp()
        if (was) askForKeyframes()
    }

    private fun stopUdp() {
        udpTimer?.cancel(false)
        udpTimer = null
        udpActive = false
        runCatching { udp?.close() }
        udp = null
        udpKey = null
    }

    /** The encoders send config and a keyframe again, as when the Mac asks. */
    private fun askForKeyframes() {
        for (ch in listOf(Channel.SCREEN, Channel.CAMERA)) listener.onFrame(this, Frame(MessageType.REQUEST_KEYFRAME, ch))
    }

    companion object {
        const val MAX_PENDING = 3L * 1024 * 1024
        /** Most bytes waiting before a run of sound is dropped (about a third of a second of 48 kHz stereo). */
        const val MAX_PENDING_AUDIO = 64L * 1024
    }
}
