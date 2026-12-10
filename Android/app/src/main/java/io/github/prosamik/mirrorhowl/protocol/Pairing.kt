package io.github.prosamik.mirrorhowl.protocol

import java.io.ByteArrayOutputStream
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64

/** Pairing by approval, like Bluetooth numeric comparison (docs/protocol.md, "Pairing by approval"). */
object ApprovalPairing {
    /** The prompt, and the whole exchange, gives up after this long (seconds). */
    const val TIMEOUT_SECONDS = 60L
    private val random = SecureRandom()

    /** 16 random bytes, base64. */
    fun makeNonce(): String = Base64.getEncoder().encodeToString(ByteArray(16).also(random::nextBytes))

    /**
     * The number both screens show: SHA-256 over "mirrorhowl-pair-v1", the device's nonce bytes, then the Mac's; the
     * first 4 digest bytes as a big-endian unsigned number, modulo 1,000,000, as 6 digits. null for a bad nonce.
     */
    fun number(deviceNonce: String, macNonce: String): String? {
        val d = decode16(deviceNonce) ?: return null
        val m = decode16(macNonce) ?: return null
        val digest = MessageDigest.getInstance("SHA-256").run {
            update("mirrorhowl-pair-v1".toByteArray(Charsets.US_ASCII)); update(d); update(m); digest()
        }
        val value = (0 until 4).fold(0L) { acc, i -> (acc shl 8) or (digest[i].toLong() and 0xFF) }
        return "%06d".format(value % 1_000_000)
    }

    private fun decode16(base64: String): ByteArray? =
        runCatching { Base64.getDecoder().decode(base64) }.getOrNull()?.takeIf { it.size == 16 }

    /** "482 913", as the screens show it. */
    fun spaced(number: String): String = if (number.length == 6) "${number.take(3)} ${number.takeLast(3)}" else number

    /** The TXT record of this device's `_mirrorhowl-dev._tcp` advert. */
    fun advertTxt(deviceId: String, name: String, model: String): Map<String, String> =
        mapOf("id" to deviceId, "name" to name, "family" to "android", "model" to model, "pv" to MirrorProtocol.VERSION.toString())
}

/**
 * The Mac's pairing QR code and link: `mirrorhowl://pair?v=1&name=…&id=…&code=…&hosts=IP,IP&port=…` (docs/protocol.md,
 * "Pairing link"). It pairs with the typed-code request, so the code keeps its one use and expiry.
 */
data class PairLink(val name: String, val id: String, val code: String, val hosts: List<String>, val port: Int?) {
    companion object {
        /** null for another scheme or path, another version, or a missing name or 6-digit code. */
        fun parse(text: String): PairLink? {
            val rest = text.trim()
            val schemeEnd = rest.indexOf("://").takeIf { it > 0 } ?: return null
            if (!rest.substring(0, schemeEnd).equals("mirrorhowl", ignoreCase = true)) return null
            val afterScheme = rest.substring(schemeEnd + 3).substringBefore('#')
            if (!afterScheme.substringBefore('?').trimEnd('/').equals("pair", ignoreCase = true)) return null
            val items = afterScheme.substringAfter('?', "").split('&').filter { it.isNotEmpty() }.map {
                percentDecode(it.substringBefore('=')) to percentDecode(it.substringAfter('=', ""))
            }
            fun value(key: String) = items.firstOrNull { it.first == key }?.second
            if (value("v")?.toIntOrNull() != 1) return null
            val name = value("name")?.takeIf { it.isNotEmpty() } ?: return null
            val code = value("code")?.filter(Char::isDigit)?.takeIf { it.length == 6 } ?: return null
            return PairLink(
                name = name, id = value("id").orEmpty(), code = code,
                hosts = value("hosts").orEmpty().split(',').map(String::trim).filter(String::isNotEmpty),
                port = value("port")?.toIntOrNull()?.takeIf { it in 1..65535 },
            )
        }

        /** %XX as UTF-8 bytes. "+" stays "+", as in Swift's URLComponents (the Mac writes a plus as %2B). */
        private fun percentDecode(s: String): String {
            if ('%' !in s) return s
            val text = StringBuilder()
            val bytes = ByteArrayOutputStream() // consecutive %XX form one UTF-8 sequence
            fun flush() { if (bytes.size() > 0) { text.append(bytes.toString(Charsets.UTF_8.name())); bytes.reset() } }
            var i = 0
            while (i < s.length) {
                val hex = if (s[i] == '%' && i + 2 < s.length) s.substring(i + 1, i + 3).toIntOrNull(16) else null
                if (hex != null) { bytes.write(hex); i += 3 } else { flush(); text.append(s[i]); i++ }
            }
            flush()
            return text.toString()
        }
    }
}
