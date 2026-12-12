package io.github.prosamik.mirrorhowl.net

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.SystemClock
import android.util.Log
import io.github.prosamik.mirrorhowl.protocol.Channel
import io.github.prosamik.mirrorhowl.protocol.Frame
import io.github.prosamik.mirrorhowl.protocol.FrameOpener
import io.github.prosamik.mirrorhowl.protocol.FrameParser
import io.github.prosamik.mirrorhowl.protocol.FrameSealer
import io.github.prosamik.mirrorhowl.protocol.Goodbye
import io.github.prosamik.mirrorhowl.protocol.MessageType
import io.github.prosamik.mirrorhowl.protocol.MirrorProtocol
import io.github.prosamik.mirrorhowl.protocol.PeerAuth
import io.github.prosamik.mirrorhowl.protocol.PeerCredential
import io.github.prosamik.mirrorhowl.protocol.PeerHandshake
import io.github.prosamik.mirrorhowl.protocol.PeerHello
import io.github.prosamik.mirrorhowl.protocol.PeerHelloReply
import io.github.prosamik.mirrorhowl.protocol.PeerRateLimiter
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import java.io.IOException
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

private const val TAG = "PeerNet"

/**
 * One authenticated, encrypted link to another paired device (docs/file-sharing.md): the side that connects sends
 * `peerHello`, the listener answers with its proof, the connecting side sends its own; every frame after that is
 * `sealed` (AES-256-GCM). Reads on its own thread; writes block the calling thread (never the main thread).
 */
class PeerSession private constructor(private val socket: Socket, private val initiator: PeerCredential?, private val lookup: ((String) -> PeerCredential?)?,
                                      private val meId: String, private val meName: String) {
    var onReady: (PeerSession) -> Unit = {}
    var onFrame: (PeerSession, Frame) -> Unit = { _, _ -> }
    /** Called once; `authenticated` false when the handshake never finished (the listener's rate limit counts it). */
    var onClose: (PeerSession, Boolean, String?) -> Unit = { _, _, _ -> }

    @Volatile var peer: PeerCredential? = null
        private set
    val remoteHost: String = socket.inetAddress?.hostAddress ?: "?"

    private val closed = AtomicBoolean(false)
    private val writeLock = Any()
    private val myNonce = PeerHandshake.makeNonce()
    private var theirNonce: ByteArray? = null
    @Volatile private var sealer: FrameSealer? = null
    private var opener: FrameOpener? = null

    private fun start() {
        Thread({ readLoop() }, "mirror-peer-read").start()
        if (initiator != null) writePlain(Frame.json(MessageType.PEER_HELLO, PeerHello(meId, meName, PeerHandshake.encode(myNonce))))
    }

    private fun readLoop() {
        var reason: String? = null
        try {
            socket.soTimeout = PeerHandshake.TIMEOUT_MS.toInt()
            val input = socket.getInputStream()
            val parser = FrameParser()
            val buf = ByteArray(256 * 1024)
            while (!closed.get()) {
                val n = input.read(buf)
                if (n < 0) break
                for (frame in parser.append(buf, 0, n)) { handle(frame); if (closed.get()) break }
            }
            if (sealer == null) reason = "The other device closed the link."
        } catch (e: SocketTimeoutException) {
            reason = if (sealer == null) "The other device did not answer." else "The link went quiet."
        } catch (e: Exception) {
            if (!closed.get()) reason = e.message ?: "The link ended."
        }
        finish(reason)
    }

    private fun handle(frame: Frame) {
        opener?.let { o ->
            val inner = o.open(frame)
            when (inner.type) {
                MessageType.PING -> send(Frame(MessageType.PONG, Channel.CONTROL, inner.payload))
                MessageType.GOODBYE -> finish(null)
                else -> onFrame(this, inner)
            }
            return
        }
        when {
            lookup != null && frame.type == MessageType.PEER_HELLO -> {
                val hello = runCatching { frame.decode<PeerHello>() }.getOrNull() ?: throw IOException("Bad hello.")
                val ni = PeerHandshake.decode(hello.nonce)
                if (peer != null || hello.protocolVersion != MirrorProtocol.VERSION || ni?.size != PeerHandshake.NONCE_SIZE) throw IOException("Bad hello.")
                val c = lookup.invoke(hello.deviceId)
                val secret = PeerHandshake.decode(c?.secret)
                if (c == null || secret?.size != 32) {
                    writePlain(Frame.json(MessageType.PEER_HELLO_REPLY, PeerHelloReply(error = "This device does not know yours. Connect both to the Mac once.", ok = false)))
                    throw IOException("Unknown device ${hello.deviceId}.")
                }
                peer = c
                theirNonce = ni
                val proof = PeerHandshake.replyProof(secret, hello.deviceId, meId, ni, myNonce)
                writePlain(Frame.json(MessageType.PEER_HELLO_REPLY, PeerHelloReply(deviceId = meId, deviceName = meName,
                    nonce = PeerHandshake.encode(myNonce), ok = true, proof = PeerHandshake.encode(proof))))
            }
            lookup != null && frame.type == MessageType.PEER_AUTH -> {
                val c = peer ?: throw IOException("Auth before hello.")
                val secret = PeerHandshake.decode(c.secret)!!
                val ni = theirNonce!!
                val auth = runCatching { frame.decode<PeerAuth>() }.getOrNull() ?: throw IOException("Bad auth.")
                if (!PeerHandshake.matches(PeerHandshake.decode(auth.proof), PeerHandshake.authProof(secret, c.id, meId, ni, myNonce))) throw IOException("Wrong proof.")
                val (i2r, r2i) = PeerHandshake.sessionKeys(secret, c.id, meId, ni, myNonce)
                opener = FrameOpener(i2r)
                sealer = FrameSealer(r2i)
                ready()
            }
            initiator != null && frame.type == MessageType.PEER_HELLO_REPLY -> {
                val c = initiator
                val reply = runCatching { frame.decode<PeerHelloReply>() }.getOrNull() ?: throw IOException("Bad answer.")
                if (!reply.ok) throw IOException(reply.error ?: "${c.name} refused the link.")
                val nr = PeerHandshake.decode(reply.nonce)
                val secret = PeerHandshake.decode(c.secret)
                if (reply.deviceId != c.id || nr?.size != PeerHandshake.NONCE_SIZE || secret?.size != 32) throw IOException("Another device answered.")
                if (!PeerHandshake.matches(PeerHandshake.decode(reply.proof), PeerHandshake.replyProof(secret, meId, c.id, myNonce, nr))) {
                    throw IOException("${c.name} could not prove who it is. Connect both devices to the Mac once.")
                }
                writePlain(Frame.json(MessageType.PEER_AUTH, PeerAuth(PeerHandshake.encode(PeerHandshake.authProof(secret, meId, c.id, myNonce, nr)))))
                val (i2r, r2i) = PeerHandshake.sessionKeys(secret, meId, c.id, myNonce, nr)
                sealer = FrameSealer(i2r)
                opener = FrameOpener(r2i)
                peer = c
                ready()
            }
            else -> throw IOException("Unexpected ${frame.type} before the link was trusted.")
        }
    }

    private fun ready() {
        runCatching { socket.soTimeout = 60_000 }
        onReady(this)
    }

    private fun writePlain(frame: Frame) = synchronized(writeLock) { socket.getOutputStream().write(frame.encoded()) }

    /** Encrypts and writes; blocks until the bytes went to the network. Throws when the link is gone. */
    fun send(frame: Frame) {
        synchronized(writeLock) {
            val s = sealer ?: throw IOException("The link is not ready.")
            if (closed.get()) throw IOException("The link to the other device ended.")
            socket.getOutputStream().write(s.seal(frame).encoded())
        }
    }

    fun close() {
        runCatching { if (sealer != null) send(Frame.json(MessageType.GOODBYE, Goodbye("Done."))) }
        finish(null)
    }

    private fun finish(reason: String?) {
        if (!closed.compareAndSet(false, true)) return
        runCatching { socket.close() }
        onClose(this, sealer != null, reason)
    }

    companion object {
        /** Connects and waits until both sides proved who they are (blocking). */
        fun connect(address: InetSocketAddress, credential: PeerCredential, meId: String, meName: String,
                    onFrame: (PeerSession, Frame) -> Unit, onClose: (String?) -> Unit): PeerSession {
            val socket = Socket()
            socket.tcpNoDelay = true
            socket.sendBufferSize = 512 * 1024
            socket.connect(address, 6_000)
            val session = PeerSession(socket, credential, null, meId, meName)
            val latch = CountDownLatch(1)
            var failure: String? = null
            session.onFrame = onFrame
            session.onReady = { latch.countDown() }
            session.onClose = { _, _, reason ->
                if (latch.count > 0) { failure = reason ?: "Could not reach ${credential.name}."; latch.countDown() } else onClose(reason)
            }
            session.start()
            if (!latch.await(PeerHandshake.TIMEOUT_MS + 1_000, TimeUnit.MILLISECONDS)) { session.finish("${credential.name} did not answer."); throw IOException("${credential.name} did not answer.") }
            failure?.let { throw IOException(it) }
            return session
        }

        fun accept(socket: Socket, meId: String, meName: String, lookup: (String) -> PeerCredential?): PeerSession =
            PeerSession(socket, null, lookup, meId, meName)
    }

    /** Starts a session made by [accept]. */
    fun begin() = start()
}

/**
 * Takes files from other paired devices: a listening socket advertised as `_mirrorhowl-peer._tcp` (TXT id, family,
 * pv). Runs only while the app's service runs (it already keeps the Mac connection), so it adds no wake-ups of its own.
 */
class PeerListener(context: Context, private val meId: String, private val meName: String, private val credentials: () -> List<PeerCredential>,
                   /** Set the new link's callbacks here (on the accept thread); it starts right after. */
                   private val onSession: (PeerSession) -> Unit) {
    private val nsd = context.getSystemService(NsdManager::class.java)
    private var server: ServerSocket? = null
    private var registration: NsdManager.RegistrationListener? = null
    private val limiter = PeerRateLimiter()
    private val active = java.util.concurrent.atomic.AtomicInteger(0)

    val isRunning: Boolean get() = server != null

    fun start() {
        if (server != null) return
        // The same port each time when it is free (48302, as on iOS), so a cached address stays right; else any.
        val s = runCatching { ServerSocket(MirrorProtocol.PEER_PORT) }.getOrNull()
            ?: try { ServerSocket(0) } catch (e: IOException) { Log.w(TAG, "no peer listener: ${e.message}"); return }
        server = s
        Thread({
            while (!s.isClosed) {
                val socket = runCatching { s.accept() }.getOrNull() ?: break
                val host = socket.inetAddress?.hostAddress ?: "?"
                if (!limiter.allow(host, active.get(), SystemClock.elapsedRealtime())) {
                    Log.i(TAG, "peer link from $host refused (rate limit)")
                    runCatching { socket.close() }
                    continue
                }
                socket.tcpNoDelay = true
                active.incrementAndGet()
                val session = PeerSession.accept(socket, meId, meName) { id -> credentials().firstOrNull { it.id == id } }
                onSession(session) // sets its callbacks; it starts below
                val outer = session.onClose
                session.onClose = { s2, authenticated, reason ->
                    active.decrementAndGet()
                    if (!authenticated) { limiter.failed(host, SystemClock.elapsedRealtime()); Log.i(TAG, "peer link from $host failed: $reason") }
                    outer(s2, authenticated, reason)
                }
                session.begin()
            }
        }, "mirror-peer-listen").start()
        val info = NsdServiceInfo().apply {
            serviceName = meName
            serviceType = MirrorProtocol.PEER_SERVICE_TYPE
            port = s.localPort
            setAttribute("id", meId)
            setAttribute("family", "android")
            setAttribute("pv", MirrorProtocol.VERSION.toString())
        }
        val l = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) { Log.i(TAG, "taking files from paired devices as ${info.serviceName}") }
            override fun onRegistrationFailed(info: NsdServiceInfo, errorCode: Int) { Log.w(TAG, "peer advert failed: $errorCode") }
            override fun onServiceUnregistered(info: NsdServiceInfo) {}
            override fun onUnregistrationFailed(info: NsdServiceInfo, errorCode: Int) {}
        }
        registration = l
        nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, l)
    }

    fun stop() {
        registration?.let { runCatching { nsd.unregisterService(it) } }
        registration = null
        runCatching { server?.close() }
        server = null
    }
}

/** Finds paired devices advertising `_mirrorhowl-peer._tcp`; [peers] maps a device id (TXT `id`) to its address. */
class PeerFinder(context: Context) {
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val _peers = MutableStateFlow<Map<String, InetSocketAddress>>(emptyMap())
    val peers: StateFlow<Map<String, InetSocketAddress>> = _peers
    private var discovery: NsdManager.DiscoveryListener? = null
    private val names = HashMap<String, String>() // service name to device id
    private val toResolve = ArrayDeque<NsdServiceInfo>()
    private var resolving = false

    @Synchronized
    fun start() {
        if (discovery != null) return
        val l = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) {}
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) { Log.w(TAG, "peer discovery failed: $errorCode"); synchronized(this@PeerFinder) { discovery = null } }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onServiceFound(info: NsdServiceInfo) = enqueue(info)
            override fun onServiceLost(info: NsdServiceInfo) {
                val id = synchronized(this@PeerFinder) { names.remove(info.serviceName) } ?: return
                _peers.update { it - id }
            }
        }
        discovery = l
        nsd.discoverServices(MirrorProtocol.PEER_SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, l)
    }

    @Synchronized
    fun stop() {
        discovery?.let { runCatching { nsd.stopServiceDiscovery(it) } }
        discovery = null
        toResolve.clear()
        resolving = false
        names.clear()
        _peers.value = emptyMap()
    }

    @Synchronized
    private fun enqueue(info: NsdServiceInfo) {
        toResolve.addLast(info)
        if (!resolving) resolveNext()
    }

    @Synchronized
    private fun resolveNext() {
        val info = toResolve.removeFirstOrNull() ?: run { resolving = false; return }
        resolving = true
        @Suppress("DEPRECATION")
        nsd.resolveService(info, object : NsdManager.ResolveListener {
            override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) = done()
            override fun onServiceResolved(resolved: NsdServiceInfo) {
                val id = resolved.attributes["id"]?.decodeToString()
                val pv = resolved.attributes["pv"]?.decodeToString()
                @Suppress("DEPRECATION")
                val host = if (android.os.Build.VERSION.SDK_INT >= 34) resolved.hostAddresses.firstOrNull { it is Inet4Address } ?: resolved.hostAddresses.firstOrNull() else resolved.host
                if (id != null && host != null && pv == MirrorProtocol.VERSION.toString()) {
                    synchronized(this@PeerFinder) { names[resolved.serviceName] = id }
                    _peers.update { it + (id to InetSocketAddress(host, resolved.port)) }
                }
                done()
            }
        })
    }

    /** Looks the device up again now (its port may have changed since it was found). Blocking, up to 4 s. */
    fun resolveNow(id: String): InetSocketAddress? {
        val name = synchronized(this) { names.entries.firstOrNull { it.value == id }?.key } ?: return _peers.value[id]
        val info = NsdServiceInfo().apply { serviceName = name; serviceType = MirrorProtocol.PEER_SERVICE_TYPE }
        val latch = CountDownLatch(1)
        var found: InetSocketAddress? = null
        @Suppress("DEPRECATION")
        runCatching {
            nsd.resolveService(info, object : NsdManager.ResolveListener {
                override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) { latch.countDown() }
                override fun onServiceResolved(resolved: NsdServiceInfo) {
                    @Suppress("DEPRECATION")
                    val host = if (android.os.Build.VERSION.SDK_INT >= 34) resolved.hostAddresses.firstOrNull { it is Inet4Address } ?: resolved.hostAddresses.firstOrNull() else resolved.host
                    if (host != null && resolved.attributes["id"]?.decodeToString() == id) found = InetSocketAddress(host, resolved.port)
                    latch.countDown()
                }
            })
        }
        latch.await(4, TimeUnit.SECONDS)
        found?.let { a -> _peers.update { it + (id to a) } }
        return found ?: _peers.value[id]
    }

    @Synchronized
    private fun done() {
        resolving = false
        resolveNext()
    }
}
