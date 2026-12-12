package io.github.prosamik.mirrorhowl.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Base64

/** Direct links and the "Send to" list. The vectors are the Mac's (MirrorHowlKit PeerSharingTests, CryptoKit). */
class PeerLinkTest {
    private val secret = ByteArray(32) { 7 }
    private val ni = ByteArray(16) { 1 }
    private val nr = ByteArray(16) { 2 }
    private fun b64(b: ByteArray) = Base64.getEncoder().encodeToString(b)

    @Test
    fun proofsMatchCryptoKit() {
        assertEquals("QCNtN04FephmTgW/+mjlmgxiq/ZTuMExNmKTzgEoLcw=", b64(PeerHandshake.replyProof(secret, "A", "B", ni, nr)))
        assertEquals("2pBEJX9hxA+MPpGf4CkZptVHVOPDLkE0BiVEn76IBRE=", b64(PeerHandshake.authProof(secret, "A", "B", ni, nr)))
        val p = PeerHandshake.replyProof(secret, "A", "B", ni, nr)
        assertTrue(PeerHandshake.matches(p, p))
        assertFalse(PeerHandshake.matches(null, p))
        assertFalse(PeerHandshake.matches(PeerHandshake.authProof(secret, "A", "B", ni, nr), p))
        assertFalse(PeerHandshake.matches(PeerHandshake.replyProof(ByteArray(32) { 8 }, "A", "B", ni, nr), p))
    }

    @Test
    fun sealedFramesMatchCryptoKitAndOpenInOrder() {
        val (i2r, r2i) = PeerHandshake.sessionKeys(secret, "A", "B", ni, nr)
        assertEquals("xknXtRcM6IrnHAUYev1ymEsUuB6mKuvw90gXDaU+ygI=", b64(i2r))
        val sealer = FrameSealer(i2r)
        val ping = Frame(MessageType.PING, Channel.CONTROL, byteArrayOf(1, 2, 3))
        val a = sealer.seal(ping)
        val b = sealer.seal(ping)
        assertEquals("+7EGVNN7q0Lhnn62lox4WVSFPNZrhK4n5Q==", b64(a.payload))
        assertEquals("IO9nZ1c0gHzz/aNgzamJe43ScUN6I389lw==", b64(b.payload))
        val opener = FrameOpener(i2r)
        assertEquals(MessageType.PING, opener.open(a).type)
        assertTrue(opener.open(b).payload.contentEquals(byteArrayOf(1, 2, 3)))
        // Wrong order, wrong direction, replay, a changed byte: all refused.
        assertTrue(runCatching { FrameOpener(i2r).open(b) }.isFailure)
        assertTrue(runCatching { FrameOpener(r2i).open(a) }.isFailure)
        val replay = FrameOpener(i2r).also { it.open(a) }
        assertTrue(runCatching { replay.open(a) }.isFailure)
        val tampered = Frame(MessageType.SEALED, Channel.CONTROL, a.payload.copyOf().also { it[0] = (it[0].toInt() xor 1).toByte() })
        assertTrue(runCatching { FrameOpener(i2r).open(tampered) }.isFailure)
    }

    @Test
    fun aWholeChunkSealsAndOpens() {
        val key = ByteArray(32) { 3 }
        val chunk = Frame(MessageType.FILE_CHUNK, Channel.FILE, ByteArray(MirrorProtocol.FILE_CHUNK_SIZE + 4) { it.toByte() })
        val sealed = FrameSealer(key).seal(chunk)
        assertEquals(chunk.encoded().size + 16, sealed.payload.size)
        assertTrue(FrameOpener(key).open(sealed).payload.contentEquals(chunk.payload))
    }

    @Test
    fun rateLimit() {
        val l = PeerRateLimiter()
        repeat(10) { assertTrue(l.allow("h", 0, 1000)) }
        assertFalse(l.allow("h", 0, 1000))
        assertTrue(l.allow("other", 0, 1000))
        assertTrue(l.allow("h", 0, 61_001))
        repeat(3) { l.failed("bad", 1000) }
        assertFalse(l.allow("bad", 0, 2000))
        assertTrue(l.allow("bad", 0, 301_001))
        assertFalse(l.allow("x", 4, 1000))
    }

    private val creds = listOf(PeerCredential("android", "P", "realme", ""), PeerCredential("ipad", "I", "iPad", ""))

    @Test
    fun onlyTheMacMeansNoChoice() {
        val t = SendTargets.list("Studio", true, emptyList(), creds, setOf("P"))
        assertEquals(listOf("mac"), t.map { it.id })
        assertFalse(SendTargets.needsChoice(t))
    }

    @Test
    fun peersThroughTheMac() {
        val t = SendTargets.list("Studio", true, listOf(PeerInfo("ipad", "I", "iPad")), creds, emptySet())
        assertEquals(listOf("mac", "relay"), t.map { it.route })
        assertTrue(SendTargets.needsChoice(t))
        assertEquals("mac", SendTargets.default(t)?.id)
    }

    @Test
    fun withoutTheMac() {
        val t = SendTargets.list("Studio", false, emptyList(), creds, setOf("P"))
        assertEquals(listOf("Studio", "realme (direct)", "iPad"), t.map { it.title })
        assertEquals("Open Mirror Howl on iPad to receive", t[2].note)
        assertEquals("P", SendTargets.default(t)?.id)
        assertTrue(SendTargets.needsChoice(t))
        assertFalse(SendTargets.needsChoice(SendTargets.list("Studio", false, emptyList(), creds, emptySet())))
    }

    private fun viaMac(vararg ids: String) =
        SendTargets.list("Studio", true, ids.map { PeerInfo(if (it == "P") "android" else "ipad", it, if (it == "P") "realme" else "iPad") }, creds, emptySet())

    @Test
    fun everyChoiceStartsOnTheMac() {
        val picked = SendChoice.fresh(viaMac("P")).pick("P")
        assertEquals("relay", picked.confirm("P")?.route)
        val next = SendChoice.fresh(viaMac("P"))
        assertEquals("mac", next.selectedId)
        assertFalse(next.picked)
    }

    @Test
    fun sendGoesOnlyToTheRowShownChecked() {
        val c = SendChoice.fresh(viaMac("P")).pick("P")
        assertEquals(null, c.confirm("mac"))
        assertEquals("P", c.confirm("P")?.id)
        assertEquals("mac", SendChoice.fresh(viaMac("P")).confirm("mac")?.id)
    }

    @Test
    fun updatesNeverMoveAPickedRow() {
        var c = SendChoice.fresh(viaMac("P")).pick("P")
        c = c.update(viaMac("I", "P"))
        assertEquals("P", c.selectedId)
        c = c.update(viaMac("I"))
        assertEquals("mac", c.selectedId)
        assertFalse(c.picked)
        c = c.update(viaMac("I", "P"))
        assertEquals("mac", c.selectedId)
        // Nothing picked: list changes keep the Mac.
        assertEquals("mac", SendChoice.fresh(viaMac("P")).update(viaMac("I", "P")).selectedId)
    }

    @Test
    fun unreachableRowsCannotBePicked() {
        val c = SendChoice.fresh(SendTargets.list("Studio", false, emptyList(), creds, setOf("P")))
        assertEquals("P", c.selectedId)
        assertEquals("P", c.pick("mac").pick("I").pick("nobody").selectedId)
    }

    @Test
    fun messagesKeepTheMacsKeys() {
        val begin = FileBegin(name = "a.png", size = 3, to = "P", transferId = 1)
        assertEquals("""{"name":"a.png","size":3,"to":"P","transferId":1}""", Frame.json(MessageType.FILE_BEGIN, begin).payload.decodeToString())
        val creds = Frame(MessageType.PEER_CREDENTIALS, Channel.CONTROL,
            """{"peers":[{"family":"ipad","id":"I","name":"iPad","secret":"c2VjcmV0"}]}""".encodeToByteArray()).decode<PeerCredentials>()
        assertEquals("iPad", creds.peers[0].name)
        val hello = Hello(deviceId = "d", deviceName = "n", features = listOf("peers"), role = "app", token = "t")
        assertTrue(Frame.json(MessageType.HELLO, hello).payload.decodeToString().contains(""""features":["peers"]"""))
    }

    @Test
    fun linksAndText() {
        assertEquals("link", ShareItems.make(1, " https://example.com/a \n").kind)
        assertEquals("https://example.com/a", ShareItems.make(1, "https://example.com/a").text)
        assertEquals("text", ShareItems.make(1, "see https://example.com").kind)
        assertEquals("text", ShareItems.make(1, "ftp://example.com").kind)
        assertEquals(null, ShareItems.webUrl("javascript:alert(1)"))
        assertEquals(null, ShareItems.webUrl("intent://x#Intent;end"))
        assertEquals(null, ShareItems.webUrl("file:///sdcard/a"))
        assertTrue(ShareItems.webUrl("HTTPS://example.com") != null)
        assertEquals(null, ShareItems.problem(ShareItem(itemId = 1, kind = "text", text = "a".repeat(ShareItems.MAX_TEXT_BYTES))))
        assertTrue(ShareItems.problem(ShareItem(itemId = 1, kind = "text", text = "a".repeat(ShareItems.MAX_TEXT_BYTES + 1))) != null)
        assertTrue(ShareItems.problem(ShareItem(itemId = 1, kind = "text", text = " ")) != null)
        assertEquals("www.apple.com", ShareItems.headline("link", "https://www.apple.com/mac", null))
        assertEquals("first", ShareItems.headline("text", "first\nsecond", null))
        val f = Frame.json(MessageType.SHARE_ITEM, ShareItem(itemId = 2, kind = "link", text = "https://x.com", to = "P"), Channel.FILE)
        assertEquals("""{"itemId":2,"kind":"link","text":"https://x.com","to":"P"}""", f.payload.decodeToString())
    }

    @Test
    fun awayDevicesComeLastStillThroughTheMacWithWhatToDo() {
        val peers = listOf(PeerInfo("iphone", "B", "iPhone", away = true), PeerInfo("ipad", "A", "iPad"))
        val t = SendTargets.list("Studio", true, peers, creds, emptySet())
        assertEquals(listOf("mac", "A", "B"), t.map { it.id })
        assertEquals("relay", t[2].route)
        assertTrue(t[2].available)
        assertEquals("Open Mirror Howl on iPhone to receive", t[2].note)
        assertEquals(null, t[1].note)
        assertEquals("Waiting for iPhone: open Mirror Howl on iPhone to receive.", HoldNotices.waiting("iPhone"))
        assertEquals("iPhone isn't open. Ask them to open Mirror Howl, then send again.", HoldNotices.notOpen("iPhone"))
        assertEquals(600L, HoldNotices.HOLD_LIMIT_SECONDS)
    }
}
