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

    fun forgetMac() = prefs.edit { listOf("token", "macServiceName", "macName", "macHost", "macPort").forEach { remove(it) } }
}
