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

/** A Mac found on the local network; the address is known once its service is resolved. */
data class DiscoveredMac(val name: String, val address: InetSocketAddress? = null)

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

    /** Looks the Mac up again (its address may have changed). */
    fun refresh() { stop(); _macs.value = emptyList(); start() }

    fun addressOf(name: String): InetSocketAddress? = _macs.value.firstOrNull { it.name == name }?.address

    @Synchronized
    private fun enqueue(info: NsdServiceInfo) {
        toResolve.addLast(info)
        if (!resolving) resolveNext()
    }

    @Synchronized
    private fun resolveNext() {
        val info = toResolve.removeFirstOrNull() ?: run { resolving = false; return }
        resolving = true
        @Suppress("DEPRECATION") // registerServiceInfoCallback is API 34+; resolveService works on every version.
        nsd.resolveService(info, object : NsdManager.ResolveListener {
            override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                Log.i("MacFinder", "resolve ${serviceInfo.serviceName} failed: $errorCode")
                resolveNext()
            }

            override fun onServiceResolved(resolved: NsdServiceInfo) {
                val host = preferredHost(resolved)
                if (host != null) {
                    val address = InetSocketAddress(host, resolved.port)
                    _macs.update { list -> list.map { if (it.name == resolved.serviceName) it.copy(address = address) else it } }
                }
                resolveNext()
            }
        })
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
