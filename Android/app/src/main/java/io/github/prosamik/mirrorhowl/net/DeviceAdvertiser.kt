package io.github.prosamik.mirrorhowl.net

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.util.Log
import io.github.prosamik.mirrorhowl.protocol.Frame
import io.github.prosamik.mirrorhowl.protocol.FrameParser
import io.github.prosamik.mirrorhowl.protocol.MessageType
import io.github.prosamik.mirrorhowl.protocol.MirrorProtocol
import io.github.prosamik.mirrorhowl.protocol.MonoClock
import io.github.prosamik.mirrorhowl.protocol.PingPayload
import java.io.IOException
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

private const val TAG = "DeviceAdvertiser"

/**
 * While the app is open and not paired it advertises `_mirrorhowl-dev._tcp` (TXT: id, name, family, model, pv) and
 * accepts the Mac's invite connections on it, so a Mac can list this phone as available (pairing by approval).
 */
class DeviceAdvertiser(context: Context) {
    private val nsd = context.getSystemService(NsdManager::class.java)
    private var server: ServerSocket? = null
    private var registration: NsdManager.RegistrationListener? = null

    val isRunning: Boolean get() = server != null

    fun start(name: String, txt: Map<String, String>, onInvite: (InviteConnection) -> Unit) {
        if (server != null) return
        val s = try { ServerSocket(0) } catch (e: IOException) { Log.w(TAG, "no listener: ${e.message}"); return }
        server = s
        Thread({
            while (!s.isClosed) {
                val socket = runCatching { s.accept() }.getOrNull() ?: break
                onInvite(InviteConnection(socket))
            }
        }, "mirror-advert").start()
        val info = NsdServiceInfo().apply {
            serviceName = name
            serviceType = MirrorProtocol.DEVICE_SERVICE_TYPE
            port = s.localPort
            txt.forEach { (k, v) -> setAttribute(k, v) }
        }
        val l = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(info: NsdServiceInfo) { Log.i(TAG, "advertising as ${info.serviceName}") }
            override fun onRegistrationFailed(info: NsdServiceInfo, errorCode: Int) { Log.w(TAG, "advert failed: $errorCode") }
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

/** One connection from a Mac to this device's advert: frames both ways, pings answered. Small messages only. */
class InviteConnection(private val socket: Socket) {
    private val closed = AtomicBoolean(false)
    private val writer = Executors.newSingleThreadExecutor { Thread(it, "mirror-invite-write") }
    var onFrame: (Frame) -> Unit = {}
    var onClose: () -> Unit = {}

    fun start() = Thread({
        val parser = FrameParser()
        val buf = ByteArray(16 * 1024)
        try {
            val input = socket.getInputStream()
            while (!closed.get()) {
                val n = input.read(buf)
                if (n < 0) break
                for (frame in parser.append(buf, 0, n)) {
                    if (frame.type == MessageType.PING) send(Frame(MessageType.PONG, frame.channel, PingPayload.pong(frame.payload, MonoClock.nowMicros())))
                    else onFrame(frame)
                }
            }
        } catch (e: Exception) {
            if (!closed.get()) Log.i(TAG, "invite connection ended: ${e.message}")
        }
        close()
    }, "mirror-invite").start()

    /** Writes on its own thread: callers may be on the main thread, where Android forbids network I/O. */
    fun send(frame: Frame, thenClose: Boolean = false) = runCatching {
        writer.execute {
            if (!closed.get()) runCatching { socket.getOutputStream().write(frame.encoded()) }.onFailure { close() }
            if (thenClose) close()
        }
    }

    fun close() {
        if (!closed.compareAndSet(false, true)) return
        runCatching { socket.close() }
        writer.shutdown()
        onClose()
    }
}
