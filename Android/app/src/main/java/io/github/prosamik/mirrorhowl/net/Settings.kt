package io.github.prosamik.mirrorhowl.net

import android.content.Context
import android.content.SharedPreferences
import androidx.core.content.edit
import java.net.InetSocketAddress
import java.util.UUID

/** What the app remembers: its device id and the paired Mac (token, NSD name, last address). Private to the app. */
class Settings(context: Context) {
    private val prefs: SharedPreferences = context.getSharedPreferences("mirror", Context.MODE_PRIVATE)

    /** Random, made once; the Mac groups this device's connections by it. */
    val deviceId: String
        get() = prefs.getString("deviceId", null) ?: UUID.randomUUID().toString().uppercase().also { id -> prefs.edit { putString("deviceId", id) } }

    var token: String?
        get() = prefs.getString("token", null)
        set(v) = prefs.edit { putString("token", v) }

    /** NSD service name of the paired Mac. */
    var macServiceName: String?
        get() = prefs.getString("macServiceName", null)
        set(v) = prefs.edit { putString("macServiceName", v) }

    var macName: String?
        get() = prefs.getString("macName", null)
        set(v) = prefs.edit { putString("macName", v) }

    /** Last address that worked, tried when NSD cannot find the Mac. */
    var macHost: String?
        get() = prefs.getString("macHost", null)
        set(v) = prefs.edit { putString("macHost", v) }

    var macPort: Int
        get() = prefs.getInt("macPort", 0)
        set(v) = prefs.edit { putInt("macPort", v) }

    val isPaired: Boolean get() = token != null && macName != null

    fun lastAddress(): InetSocketAddress? {
        val host = macHost ?: return null
        return if (macPort > 0) InetSocketAddress.createUnresolved(host, macPort) else null
    }

    /** Secrets for direct links to the other paired devices, as the Mac last gave them (docs/file-sharing.md). */
    var peerCredentials: List<io.github.prosamik.mirrorhowl.protocol.PeerCredential>
        get() = prefs.getString("peerCredentials", null)?.let {
            runCatching { io.github.prosamik.mirrorhowl.protocol.WireJson.decodeFromString<io.github.prosamik.mirrorhowl.protocol.PeerCredentials>(it).peers }.getOrNull()
        }.orEmpty()
        set(v) = prefs.edit { putString("peerCredentials", io.github.prosamik.mirrorhowl.protocol.WireJson.encodeToString(io.github.prosamik.mirrorhowl.protocol.PeerCredentials(v))) }

    /** Links and texts received, newest first (at most 100). */
    var receivedItems: List<io.github.prosamik.mirrorhowl.protocol.ReceivedShare>
        get() = prefs.getString("receivedItems", null)?.let {
            runCatching { io.github.prosamik.mirrorhowl.protocol.WireJson.decodeFromString<List<io.github.prosamik.mirrorhowl.protocol.ReceivedShare>>(it) }.getOrNull()
        }.orEmpty()
        set(v) = prefs.edit { putString("receivedItems", io.github.prosamik.mirrorhowl.protocol.WireJson.encodeToString(v)) }

    fun forgetMac() = prefs.edit { listOf("token", "macServiceName", "macName", "macHost", "macPort", "peerCredentials").forEach { remove(it) } }
}
