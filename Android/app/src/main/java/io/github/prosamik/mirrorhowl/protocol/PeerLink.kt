package io.github.prosamik.mirrorhowl.protocol

import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * Direct links between paired devices (docs/file-sharing.md), the same as MirrorHowlKit's PeerSharing.swift. Both
 * sides prove they hold the secret the Mac issued for the pair (HMAC-SHA256 over both ids and nonces), then derive one
 * AES-256-GCM key per direction (HKDF-SHA256) and send every frame as a `sealed` frame.
 */
object PeerHandshake {
    const val NONCE_SIZE = 16
    const val TIMEOUT_MS = 5_000L

    private val random = SecureRandom()
    private val b64 = Base64.getEncoder()
    private val b64d = Base64.getDecoder()

    fun makeNonce(): ByteArray = ByteArray(NONCE_SIZE).also { random.nextBytes(it) }
    fun encode(bytes: ByteArray): String = b64.encodeToString(bytes)
    fun decode(text: String?): ByteArray? = text?.let { runCatching { b64d.decode(it) }.getOrNull() }

    private fun proof(label: String, secret: ByteArray, initiator: String, responder: String, ni: ByteArray, nr: ByteArray): ByteArray =
        UdpVideo.hmac(secret, "$label|$initiator|$responder|".encodeToByteArray() + ni + nr)

    /** The listener's proof, in [PeerHelloReply]. */
    fun replyProof(secret: ByteArray, initiator: String, responder: String, ni: ByteArray, nr: ByteArray) =
        proof("mirrorhowl-peer-reply-v1", secret, initiator, responder, ni, nr)

    /** The connecting side's proof, in [PeerAuth]. */
    fun authProof(secret: ByteArray, initiator: String, responder: String, ni: ByteArray, nr: ByteArray) =
        proof("mirrorhowl-peer-auth-v1", secret, initiator, responder, ni, nr)

    fun matches(received: ByteArray?, expected: ByteArray): Boolean =
        received != null && received.size == expected.size && MessageDigest.isEqual(received, expected)

    /** (initiator to responder, responder to initiator). */
    fun sessionKeys(secret: ByteArray, initiator: String, responder: String, ni: ByteArray, nr: ByteArray): Pair<ByteArray, ByteArray> {
        val salt = ni + nr
        fun key(direction: String) = UdpVideo.hkdf(secret, salt, "mirrorhowl-peer-session-v1|$direction".encodeToByteArray())
        return key("$initiator>$responder") to key("$responder>$initiator")
    }
}

/** AES-256-GCM per frame; nonce = 4 zero bytes + u64 counter (per direction, from 0, never sent). */
class FrameSealer(private val key: ByteArray) {
    var counter = 0L
        private set

    fun seal(frame: Frame): Frame {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce(counter)))
        val out = c.doFinal(frame.encoded())
        counter++
        return Frame(MessageType.SEALED, Channel.CONTROL, out)
    }

    companion object {
        fun nonce(counter: Long): ByteArray = ByteArray(4) + ByteWriter(8).u64(counter).toByteArray()
    }
}

class FrameOpener(private val key: ByteArray) {
    var counter = 0L
        private set

    /** The inner frame; throws for a wrong key, order or byte. */
    fun open(frame: Frame): Frame {
        if (frame.type != MessageType.SEALED || frame.payload.size < 16 + 6) throw ProtocolException("Bad sealed frame.")
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, FrameSealer.nonce(counter)))
        val plain = try { c.doFinal(frame.payload) } catch (e: Exception) { throw ProtocolException("A sealed frame did not open.") }
        counter++
        val parser = FrameParser()
        val frames = parser.append(plain)
        if (frames.size != 1 || parser.pendingByteCount != 0 || frames[0].type == MessageType.SEALED) throw ProtocolException("Bad sealed frame.")
        return frames[0]
    }
}

/** The listener's guard: 10 links a minute per address, 3 failed handshakes block it 5 minutes, 4 links at once. */
class PeerRateLimiter(private val maxAttempts: Int = 10, private val maxFailures: Int = 3, private val blockMs: Long = 300_000, private val maxActive: Int = 4) {
    private val attempts = HashMap<String, MutableList<Long>>()
    private val failures = HashMap<String, MutableList<Long>>()

    @Synchronized
    fun allow(host: String, active: Int, now: Long): Boolean {
        if (active >= maxActive) return false
        val f = failures[host]?.apply { removeAll { now - it >= blockMs } }
        if (f != null && f.size >= maxFailures) return false
        val a = attempts.getOrPut(host) { ArrayList() }.apply { removeAll { now - it >= 60_000 } }
        if (a.size >= maxAttempts) return false
        a += now
        return true
    }

    @Synchronized
    fun failed(host: String, now: Long) { failures.getOrPut(host) { ArrayList() } += now }
}

/** Waiting for an away device: the same words as MirrorHowlKit's HoldNotices. */
object HoldNotices {
    /** How long the Mac holds something for an away device, in seconds. */
    const val HOLD_LIMIT_SECONDS = 10 * 60L

    fun openToReceive(device: String) = "Open Mirror Howl on $device to receive"
    fun waiting(device: String) = "Waiting for $device: open Mirror Howl on $device to receive."
    fun heldItem(device: String) = "$device gets it when Mirror Howl opens there (within 10 minutes)."
    fun notOpen(device: String) = "$device isn't open. Ask them to open Mirror Howl, then send again."
}

/** One entry of "Send to". `route`: "mac", "relay", "direct" or null when it can't be reached now (`note` says why). */
data class SendTarget(val id: String, val title: String, val family: String?, val route: String?, val note: String? = null) {
    val available: Boolean get() = route != null
}

/** What "Send to" lists, as in MirrorHowlKit's SendTargets. */
object SendTargets {
    const val MAC = "mac"

    fun list(macName: String, macConnected: Boolean, macPeers: List<PeerInfo>, credentials: List<PeerCredential>, reachable: Set<String>): List<SendTarget> {
        val byName = compareBy<SendTarget, String>(String.CASE_INSENSITIVE_ORDER) { it.title }
        if (macConnected) {
            // Away devices last: the Mac holds what goes to them until Mirror Howl opens there.
            val peers = macPeers.map { SendTarget(it.id, it.name, it.family, "relay", if (it.away == true) HoldNotices.openToReceive(it.name) else null) }
            return listOf(SendTarget(MAC, macName, null, "mac")) + peers.filter { it.note == null }.sortedWith(byName) +
                peers.filter { it.note != null }.sortedWith(byName)
        }
        val peers = credentials.map { c ->
            if (c.id in reachable) SendTarget(c.id, "${c.name} (direct)", c.family, "direct")
            else SendTarget(c.id, c.name, c.family, null,
                if (c.family == "android") "Open Mirror Howl on ${c.name}, on the same Wi-Fi" else HoldNotices.openToReceive(c.name))
        }
        return listOf(SendTarget(MAC, macName, null, null, "Not connected")) +
            peers.filter { it.available }.sortedWith(byName) + peers.filter { !it.available }.sortedWith(byName)
    }

    fun default(targets: List<SendTarget>): SendTarget? = targets.firstOrNull { it.available }

    /** Ask only when the Mac isn't the one place a file can go. */
    fun needsChoice(targets: List<SendTarget>): Boolean {
        val available = targets.filter { it.available }
        return available.isNotEmpty() && !(available.size == 1 && available[0].route == "mac")
    }
}

/**
 * One "Send to" choice, as in MirrorHowlKit's SendChoice. A new one for every share and after every send, so it starts
 * on the default (the Mac when it is connected), never on the last device; list updates never move a row the person
 * picked; and Send goes only to the row that was shown checked.
 */
data class SendChoice(val targets: List<SendTarget> = emptyList(), val selectedId: String = SendTargets.MAC, val picked: Boolean = false) {
    /** The row shown checked, when it can be sent to. */
    val selected: SendTarget? get() = targets.firstOrNull { it.id == selectedId && it.available }

    /** New targets: the picked row stays while it can be reached; when it goes, or nothing was picked, the default. */
    fun update(new: List<SendTarget>): SendChoice =
        if (picked && new.any { it.id == selectedId && it.available }) copy(targets = new)
        else SendChoice(new, SendTargets.default(new)?.id ?: SendTargets.MAC, false)

    /** The person tapped a row; rows that can't be reached are ignored. */
    fun pick(id: String): SendChoice = if (targets.any { it.id == id && it.available }) copy(selectedId = id, picked = true) else this

    /** Send tapped while [shownId] was checked: that target, or null when the checked row changed or can't be reached. */
    fun confirm(shownId: String): SendTarget? = if (shownId == selectedId) selected else null

    companion object {
        /** A fresh choice over [targets]: the default, nothing picked. */
        fun fresh(targets: List<SendTarget>) = SendChoice().update(targets)
    }
}

/** Links and text, as in MirrorHowlKit's ShareItems. */
object ShareItems {
    const val MAX_TEXT_BYTES = 100 * 1024

    /** One http(s) URL alone is a link; anything else is text. */
    fun make(itemId: Long, raw: String, title: String? = null): ShareItem {
        val t = raw.trim()
        val link = t.none { it.isWhitespace() } && webUrl(t) != null
        return ShareItem(itemId = itemId, kind = if (link) "link" else "text", text = if (link) t else raw, title = title)
    }

    fun problem(item: ShareItem): String? = when {
        item.text.isBlank() -> "Nothing to share."
        item.text.encodeToByteArray().size > MAX_TEXT_BYTES -> "The text is larger than 100 KB."
        (item.title?.length ?: 0) > 2048 -> "The title is too long."
        item.kind != "link" && item.kind != "text" -> "Unknown item."
        else -> null
    }

    /** Only http and https open by themselves; anything else is shown. */
    fun webUrl(text: String): java.net.URI? {
        val u = runCatching { java.net.URI(text.trim()) }.getOrNull() ?: return null
        val scheme = u.scheme?.lowercase() ?: return null
        return if ((scheme == "http" || scheme == "https") && !u.host.isNullOrEmpty()) u else null
    }

    fun headline(kind: String, text: String, title: String?): String = if (kind == "link") {
        title?.takeIf { it.isNotEmpty() } ?: webUrl(text)?.host ?: text
    } else {
        val line = text.lineSequence().firstOrNull() ?: text
        if (line.length > 80) line.take(80) + "…" else line
    }
}

/** A link or text this phone received, for the Received list. */
@kotlinx.serialization.Serializable
data class ReceivedShare(val from: String, val kind: String, val receivedAt: Long, val text: String, val title: String? = null) {
    val headline: String get() = ShareItems.headline(kind, text, title)
}
