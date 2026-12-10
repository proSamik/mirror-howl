package io.github.prosamik.mirrorhowl.net

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.util.Log
import io.github.prosamik.mirrorhowl.protocol.MirrorProtocol
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.update
import java.net.Inet4Address
import java.net.InetSocketAddress

/**
 * A Mac found on the local network; the address and id (TXT `id`, also in its pairing link) are known once its service
 * is resolved. [extra] are more addresses to try, from a pairing link or typed in.
 */
data class DiscoveredMac(
    val name: String,
    val address: InetSocketAddress? = null,
    val id: String? = null,
    val extra: List<InetSocketAddress> = emptyList(),
)

/**
 * Finds Macs advertising `_devmirror._tcp` with NSD (mDNS). Each found service is resolved for its address; NSD
 * resolves one at a time, so they wait in line.
 */
class MacFinder(context: Context) {
    private val nsd = context.getSystemService(NsdManager::class.java)
    private val _macs = MutableStateFlow<List<DiscoveredMac>>(emptyList())
    val macs: StateFlow<List<DiscoveredMac>> = _macs
    private val _error = MutableStateFlow<String?>(null)
    val error: StateFlow<String?> = _error

    private var discovery: NsdManager.DiscoveryListener? = null
    private val toResolve = ArrayDeque<NsdServiceInfo>()
    private var resolving = false
    private var resolveTicket = 0
    /** Resolves with tickets up to this one were started before the last refresh. */
    @Volatile private var staleUpTo = 0
    private val timeouts = android.os.Handler(android.os.Looper.getMainLooper())

    fun start() {
        if (discovery != null) return
        val l = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) { _error.value = null }
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                _error.value = "Could not look for Macs on this network (error $errorCode)."
                discovery = null
            }
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onServiceFound(info: NsdServiceInfo) {
                _macs.update { list -> if (list.any { it.name == info.serviceName }) list else (list + DiscoveredMac(info.serviceName)).sortedBy { it.name } }
                enqueue(info)
            }
            override fun onServiceLost(info: NsdServiceInfo) {
                _macs.update { list -> list.filterNot { it.name == info.serviceName } }
            }
        }
        discovery = l
        nsd.discoverServices(MirrorProtocol.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, l)
    }

    fun stop() {
        discovery?.let { runCatching { nsd.stopServiceDiscovery(it) } }
        discovery = null
    }

    /** Called (on a binder thread) each time a Mac's address is resolved. */
    @Volatile var onResolved: ((DiscoveredMac) -> Unit)? = null
    private var lastRefresh = 0L

    /**
     * Looks the Mac up again (its address may have changed). Resolves still waiting from before are dropped. At most
     * every 10 s: restarting discovery again at once (two failures in a row) can leave Android's NSD with none running.
     */
    @Synchronized
    fun refresh() {
        val now = android.os.SystemClock.elapsedRealtime()
        if (now - lastRefresh < 10_000) return
        lastRefresh = now
        stop()
        toResolve.clear()
        resolving = false
        staleUpTo = resolveTicket
        _macs.value = emptyList()
        start()
    }

    fun addressOf(name: String): InetSocketAddress? = _macs.value.firstOrNull { it.name == name }?.address

    /** The Mac with this id (a pairing link's), else the one with this name. */
    fun find(id: String, name: String): DiscoveredMac? =
        _macs.value.firstOrNull { id.isNotEmpty() && it.id == id } ?: _macs.value.firstOrNull { it.name == name }

    @Synchronized
    private fun enqueue(info: NsdServiceInfo) {
        toResolve.addLast(info)
        if (!resolving) resolveNext()
    }

    @Synchronized
    private fun resolveNext() {
        val info = toResolve.removeFirstOrNull() ?: run { resolving = false; return }
        resolving = true
        val ticket = ++resolveTicket
        // A resolve whose service went away (the Mac app restarted) may never call back: move on after 5 s, else the
        // line stalls and the Mac's new port is never learned.
        timeouts.postDelayed({ finished(ticket) }, 5_000)
        @Suppress("DEPRECATION") // registerServiceInfoCallback is API 34+; resolveService works on every version.
        nsd.resolveService(info, object : NsdManager.ResolveListener {
            override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                Log.i("MacFinder", "resolve ${serviceInfo.serviceName} failed: $errorCode")
                finished(ticket)
            }

            override fun onServiceResolved(resolved: NsdServiceInfo) {
                if (ticket <= staleUpTo) return // from before a refresh
                val host = preferredHost(resolved)
                val id = resolved.attributes["id"]?.decodeToString()
                if (host != null) {
                    val address = InetSocketAddress(host, resolved.port)
                    _macs.update { list -> list.map { if (it.name == resolved.serviceName) it.copy(address = address, id = id) else it } }
                    onResolved?.invoke(DiscoveredMac(resolved.serviceName, address, id))
                }
                finished(ticket)
            }
        })
    }

    /** The resolve with this ticket ended (or timed out): the next one starts, once. */
    @Synchronized
    private fun finished(ticket: Int) {
        if (ticket != resolveTicket || !resolving) return
        resolving = false
        resolveNext()
    }

    /** IPv4 when there is one (IPv6 link-local needs a scope that NSD does not always give). */
    @Suppress("DEPRECATION")
    private fun preferredHost(info: NsdServiceInfo): java.net.InetAddress? {
        if (android.os.Build.VERSION.SDK_INT >= 34) {
            return info.hostAddresses.firstOrNull { it is Inet4Address } ?: info.hostAddresses.firstOrNull()
        }
        return info.host
    }
}
