package io.github.prosamik.mirrorhowl.protocol

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.util.Base64

/** Pairing by approval and the pairing link, against the Mac's MirrorHowlKit (ApprovalPairing.swift, PairLink.swift). */
class PairingTest {
    private val ones = "AQEBAQEBAQEBAQEBAQEBAQ==" // 16 x 0x01
    private val twos = "AgICAgICAgICAgICAgICAg==" // 16 x 0x02

    @Test
    fun comparisonNumberMatchesTheMac() {
        // The vector in docs/protocol.md and ApprovalPairingTests.swift.
        assertEquals("040554", ApprovalPairing.number(ones, twos))
        // Computed with Python hashlib: sha256(b"mirrorhowl-pair-v1" + device + mac)[:4] big-endian % 1_000_000.
        assertEquals("705918", ApprovalPairing.number("AAECAwQFBgcICQoLDA0ODw==", "EBESExQVFhcYGRobHB0eHw=="))
        assertEquals("119354", ApprovalPairing.number("/////////////////////w==", "AAAAAAAAAAAAAAAAAAAAAA=="))
        // Device first: swapping the nonces gives another number. A nonce that is not 16 bytes gives none.
        assertNotEquals("040554", ApprovalPairing.number(twos, ones))
        assertNull(ApprovalPairing.number("short", twos))
        assertNull(ApprovalPairing.number(ones, "AQID"))
        assertEquals("482 913", ApprovalPairing.spaced("482913"))
    }

    @Test
    fun noncesAreRandom16Bytes() {
        val n = ApprovalPairing.makeNonce()
        assertEquals(16, Base64.getDecoder().decode(n).size)
        assertNotEquals(n, ApprovalPairing.makeNonce())
    }

    @Test
    fun messagesAsTheMacWritesThem() {
        assertEquals(5, MessageType.PAIR_APPROVAL_REQUEST.code)
        assertEquals(6, MessageType.PAIR_CHALLENGE.code)
        assertEquals(7, MessageType.PAIR_INVITE.code)
        assertEquals(8, MessageType.PAIR_DECISION.code)
        val request = PairApprovalRequest(deviceFamily = "android", deviceId = "D", deviceName = "realme", model = "RMX3761", nonce = ones)
        assertEquals(
            """{"deviceFamily":"android","deviceId":"D","deviceName":"realme","model":"RMX3761","nonce":"$ones","protocolVersion":1}""",
            Frame.json(MessageType.PAIR_APPROVAL_REQUEST, request).payload.decodeToString(),
        )
        assertEquals("""{"nonce":"x"}""", Frame.json(MessageType.PAIR_CHALLENGE, PairChallenge("x")).payload.decodeToString())
        assertEquals("""{"allow":false}""", Frame.json(MessageType.PAIR_DECISION, PairDecision(allow = false)).payload.decodeToString())
        assertEquals(
            """{"allow":true,"deviceFamily":"android","deviceId":"D","deviceName":"realme","model":"RMX3761"}""",
            WireJson.encodeToString(PairDecision.serializer(), PairDecision(true, "android", "D", "realme", "RMX3761")),
        )
        // Swift's encoder without sorted keys would write this order: decoding must not care.
        val invite = WireJson.decodeFromString(PairInvite.serializer(), """{"protocolVersion":1,"macName":"Studio Mac","serviceName":"Studio Mac","nonce":"$twos"}""")
        assertEquals(PairInvite("Studio Mac", twos, 1, "Studio Mac"), invite)
        // A whole frame: u32 length, type, channel, payload.
        assertEquals("0000000f" + "0600" + """{"nonce":"x"}""".toByteArray().toHex(), Frame.json(MessageType.PAIR_CHALLENGE, PairChallenge("x")).encoded().toHex())
    }

    @Test
    fun advert() {
        assertEquals(
            mapOf("id" to "D", "name" to "realme", "family" to "android", "model" to "RMX3761", "pv" to "1"),
            ApprovalPairing.advertTxt("D", "realme", "RMX3761"),
        )
    }

    @Test
    fun pairLink() {
        // As the Mac's PairLink.url writes it: spaces %20, "+" %2B, "&" %26.
        val link = PairLink.parse("mirrorhowl://pair?v=1&name=Sam%E2%80%99s%20Mac%2B%26Co&id=AB12&code=042917&hosts=192.168.0.5,10.0.0.2&port=52814")
        assertEquals(PairLink("Sam’s Mac+&Co", "AB12", "042917", listOf("192.168.0.5", "10.0.0.2"), 52814), link)
        // Empty hosts and port are allowed; the Mac is then found over NSD.
        assertEquals(PairLink("M", "", "123456", emptyList(), null), PairLink.parse("MirrorHowl://pair?v=1&name=M&id=&code=123456&hosts=&port="))
        // Another version, scheme or path, no name, or not 6 digits: not a pairing link.
        assertNull(PairLink.parse("mirrorhowl://pair?v=2&name=M&code=123456"))
        assertNull(PairLink.parse("https://pair?v=1&name=M&code=123456"))
        assertNull(PairLink.parse("mirrorhowl://open?v=1&name=M&code=123456"))
        assertNull(PairLink.parse("mirrorhowl://pair?v=1&name=&code=123456"))
        assertNull(PairLink.parse("mirrorhowl://pair?v=1&name=M&code=12345"))
    }
}
