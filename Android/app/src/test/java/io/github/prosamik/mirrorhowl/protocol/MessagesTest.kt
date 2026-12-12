package io.github.prosamik.mirrorhowl.protocol

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** The JSON payloads of docs/protocol.md, byte for byte as the Mac writes them (sorted keys, no spaces). */
class MessagesTest {
    private fun json(type: MessageType, bytes: Frame) = bytes.payload.decodeToString().also { assertEquals(type, bytes.type) }
    private fun keys(s: String): List<String> = (Json.parseToJsonElement(s) as JsonObject).keys.toList()

    @Test
    fun pairRequest() {
        val f = Frame.json(MessageType.PAIR_REQUEST, PairRequest(code = "042917", deviceId = "6F1C", deviceName = "Pixel"))
        assertEquals("""{"code":"042917","deviceId":"6F1C","deviceName":"Pixel","protocolVersion":1}""", json(MessageType.PAIR_REQUEST, f))
    }

    @Test
    fun hello() {
        val f = Frame.json(MessageType.HELLO, Hello(deviceId = "6F1C", deviceName = "Pixel", role = "broadcast", token = "ab"))
        assertEquals("""{"deviceId":"6F1C","deviceName":"Pixel","protocolVersion":1,"role":"broadcast","token":"ab"}""", json(MessageType.HELLO, f))
    }

    @Test
    fun answersFromTheMac() {
        val ok = WireJson.decodeFromString<PairResult>("""{"ok": true, "token": "${"a".repeat(64)}", "macName": "Studio Mac"}""")
        assertTrue(ok.ok); assertEquals("Studio Mac", ok.macName); assertEquals(64, ok.token!!.length)
        val bad = WireJson.decodeFromString<PairResult>("""{"ok": false, "error": "Wrong code. ..."}""")
        assertFalse(bad.ok); assertNull(bad.token)
        val auth = WireJson.decodeFromString<AuthResult>("""{"ok": true, "macName": "M", "connection": "direct"}""")
        assertEquals("direct", auth.connection)
        // Android control only for a Mac that lists it; an older Mac sends no features.
        assertEquals(listOf("androidControl"), WireJson.decodeFromString<AuthResult>("""{"ok":true,"features":["androidControl"]}""").features)
        assertNull(auth.features)
        assertTrue(MessageType.CONTROL_STATE.isAndroidControl && MessageType.TOUCH.isAndroidControl)
        assertFalse(MessageType.DEVICE_INFO.isAndroidControl || MessageType.PAIR_DECISION.isAndroidControl)
        val offer = WireJson.decodeFromString<UdpOffer>("""{"port":51000,"salt":"AAEC","sessionId":4294967295}""")
        assertEquals(4294967295L, offer.sessionId)
        val fb = WireJson.decodeFromString<VideoFeedback>("""{"channel":1,"lossPercent":2.5,"received":120}""")
        assertEquals(2.5, fb.lossPercent, 0.0)
        // A newer Mac may add keys: ignored, not fatal.
        assertTrue(WireJson.decodeFromString<AuthResult>("""{"ok":true,"somethingNew":[1]}""").ok)
    }

    @Test
    fun optionalFieldsAreLeftOut() {
        assertEquals("""{"on":true,"position":"front"}""", Frame.json(MessageType.CAMERA_STATUS, CameraStatus(on = true, position = "front")).payload.decodeToString())
        assertEquals("""{"transferId":7}""", Frame.json(MessageType.FILE_END, FileEnd(7)).payload.decodeToString())
        assertEquals("""{"ok":true,"savedName":"photo 2.png","transferId":7}""", WireJson.encodeToString(FileAck.serializer(), FileAck(ok = true, savedName = "photo 2.png", transferId = 7)))
        assertEquals("""{"contentType":"public.png","name":"photo.png","size":700000,"transferId":7}""",
            WireJson.encodeToString(FileBegin.serializer(), FileBegin(contentType = "public.png", name = "photo.png", size = 700000, transferId = 7)))
        assertEquals("""{"inFront":true}""", WireJson.encodeToString(AppState.serializer(), AppState(true)))
        assertEquals("""{"paused":true}""", WireJson.encodeToString(ExtensionStatus.serializer(), ExtensionStatus(paused = true)))
    }

    @Test
    fun deviceInfoHasEveryFieldTheMacReadsInSortedOrder() {
        val info = DeviceInfo(
            appBundleId = "com.prosamik.mirrorhowl", cornerRadii = listOf(30.0, 30.0, 30.0, 30.0),
            cutout = Cutout("M 0.5 0 L 0.52 0.01 Z", listOf(listOf(0.45, 0.0, 0.1, 0.03))), deviceFamily = "android", deviceId = "6F1C", displayCornerRadius = 24.0,
            model = "RMX3761", name = "realme", orientation = 1, scale = 2.0, screenHeightPixels = 1600, screenHeightPoints = 800.0,
            screenWidthPixels = 720, screenWidthPoints = 360.0, systemName = "Android", systemVersion = "15",
        )
        val s = WireJson.encodeToString(DeviceInfo.serializer(), info)
        val k = keys(s)
        assertEquals(k.sorted(), k)
        assertEquals(listOf("appBundleId", "cornerRadii", "cutout", "deviceFamily", "deviceId", "displayCornerRadius", "model", "name", "orientation", "scale",
            "screenHeightPixels", "screenHeightPoints", "screenWidthPixels", "screenWidthPoints", "systemName", "systemVersion"), k)
        assertEquals("android", Json.parseToJsonElement(s).jsonObject["deviceFamily"].toString().trim('"'))
        assertTrue(s.contains(""""cornerRadii":[30.0,30.0,30.0,30.0],"cutout":{"path":"M 0.5 0 L 0.52 0.01 Z","rects":[[0.45,0.0,0.1,0.03]]}"""))
        // No cutout: the key is left out; a cutout without an outline (Android 10 and 11) has rects only.
        assertFalse(WireJson.encodeToString(DeviceInfo.serializer(), info.copy(cutout = null)).contains("cutout"))
        assertEquals("""{"rects":[[0.0,0.0,1.0,0.05]]}""", WireJson.encodeToString(Cutout.serializer(), Cutout(null, listOf(listOf(0.0, 0.0, 1.0, 0.05)))))
    }

    @Test
    fun cameraCapabilitiesCarryEveryKeyTheMacsDecoderNeeds() {
        val k = keys(WireJson.encodeToString(CameraCapabilities.serializer(), CameraCapabilities(on = true, lenses = listOf("front"))))
        assertEquals(k.sorted(), k)
        val required = listOf("on", "lenses", "lens", "minZoom", "maxZoom", "zoom", "zoomSwitchOvers", "cinematicSupported", "cinematic",
            "centerStageSupported", "centerStage", "portraitEffectActive", "studioLightActive", "reactionsEnabled", "backgroundReplacementActive",
            "focusPointSupported", "exposurePointSupported", "minExposureBias", "maxExposureBias", "exposureBias", "focusExposureLocked",
            "whiteBalanceLocked", "torchSupported", "torchLevel", "resolutions", "resolution", "frameRates", "frameRate", "hdrSupported", "hdr",
            "stabilizationModes", "stabilization", "exposureMode", "manualExposureSupported", "minISO", "maxISO", "iso", "minShutter",
            "maxShutter", "shutter", "exposureOffset", "focusMode", "manualFocusSupported", "lensPosition", "whiteBalanceMode",
            "manualWhiteBalanceSupported", "temperature", "tint", "colorSpaces", "colorSpace")
        assertTrue(required.filterNot { it in k }.toString(), k.containsAll(required))
    }

    @Test
    fun cameraSettingsFromTheMac() {
        val s = WireJson.decodeFromString<CameraSettings>("""{"lens":"backWide","zoom":2,"focusPoint":{"x":0.5,"y":0.25},"hdr":true}""")
        assertEquals("backWide", s.lens); assertEquals(2.0, s.zoom!!, 0.0); assertEquals(0.25, s.focusPoint!!.y, 0.0)
        assertTrue(WireJson.decodeFromString<CameraSettings>("{}").isEmpty)
    }

    @Test
    fun waitingForAnAwayDevice() {
        val wait = Frame(MessageType.FILE_WAIT, Channel.FILE,
            """{"message":"Waiting for iPhone: open Mirror Howl on iPhone to receive.","transferId":7,"waiting":true}""".encodeToByteArray())
            .decode<FileWait>()
        assertEquals(7L, wait.transferId)
        assertTrue(wait.waiting)
        assertEquals(0x5C, MessageType.FILE_WAIT.code)
        val list = Frame(MessageType.PEER_LIST, Channel.FILE,
            """{"peers":[{"away":true,"family":"iphone","id":"B","name":"iPhone"},{"family":"ipad","id":"A","name":"iPad"}]}""".encodeToByteArray())
            .decode<PeerList>()
        assertEquals(true, list.peers[0].away)
        assertNull(list.peers[1].away)
    }
}
