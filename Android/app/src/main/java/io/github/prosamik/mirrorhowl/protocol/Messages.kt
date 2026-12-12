package io.github.prosamik.mirrorhowl.protocol

import kotlinx.serialization.Serializable

// JSON messages of docs/protocol.md. Properties are in alphabetical order, the order the Mac writes them in
// (Swift's sortedKeys), so both sides produce the same bytes. Optional fields are left out when null.

@Serializable
data class Hello(
    val deviceId: String,
    val deviceName: String,
    /** What this app understands beyond version 1: [MirrorProtocol.FEATURE_PEERS]. */
    val features: List<String>? = null,
    val protocolVersion: Int = MirrorProtocol.VERSION,
    /** "app" or "broadcast". */
    val role: String,
    val token: String,
)

@Serializable
data class PairRequest(
    val code: String,
    val deviceId: String,
    val deviceName: String,
    val protocolVersion: Int = MirrorProtocol.VERSION,
)

@Serializable
data class PairResult(val error: String? = null, val macName: String? = null, val ok: Boolean, val token: String? = null)

// Pairing by approval (docs/protocol.md): both sides send a 16-byte nonce (base64) and show ApprovalPairing.number.

/** Device to Mac: pair with me; the Mac answers [PairChallenge], then [PairResult] once its user decides. */
@Serializable
data class PairApprovalRequest(
    /** "android". */
    val deviceFamily: String? = null,
    val deviceId: String,
    val deviceName: String,
    val model: String? = null,
    val nonce: String,
    val protocolVersion: Int = MirrorProtocol.VERSION,
)

@Serializable
data class PairChallenge(val nonce: String)

/** Mac to device, on the device's advert: the Mac's user clicked Pair. `serviceName` is the Mac's `_devmirror._tcp` name. */
@Serializable
data class PairInvite(val macName: String, val nonce: String, val protocolVersion: Int, val serviceName: String)

/** Device to Mac, the answer to an invite; with `allow` the device says who it is. */
@Serializable
data class PairDecision(
    val allow: Boolean,
    val deviceFamily: String? = null,
    val deviceId: String? = null,
    val deviceName: String? = null,
    val model: String? = null,
)

@Serializable
data class AuthResult(
    /** The Mac's Connection setting, "direct" or "router". */
    val connection: String? = null,
    val error: String? = null,
    /** What the Mac understands beyond protocol version 1, such as "androidControl" (0x60 to 0x67). Absent: an older Mac. */
    val features: List<String>? = null,
    val macName: String? = null,
    val ok: Boolean,
)

@Serializable
data class Goodbye(val reason: String)

@Serializable
data class AppState(val inFront: Boolean)

@Serializable
data class ConnectionPreference(val mode: String)

/** Sent by the screen connection when capture pauses (screen off) or resumes. */
@Serializable
data class ExtensionStatus(val memoryMB: Int? = null, val paused: Boolean? = null, val peakMB: Int? = null)

/**
 * Screen geometry and identity. Sizes are for the screen held upright (portrait); on Android "points" are dp.
 * `orientation` uses the CGImagePropertyOrientation numbers: 1 upright, 3 upside down, 6 and 8 landscape.
 */
@Serializable
data class DeviceInfo(
    val appBundleId: String? = null,
    /** Corner radii in dp, [topLeft, topRight, bottomRight, bottomLeft] of the upright screen (docs/android.md). */
    val cornerRadii: List<Double>? = null,
    /** The notch or punch hole of the upright screen; absent when there is none. */
    val cutout: Cutout? = null,
    /** "android" (docs/android.md). */
    val deviceFamily: String,
    val deviceId: String,
    val displayCornerRadius: Double? = null,
    val model: String,
    val name: String,
    val orientation: Int,
    val scale: Double,
    val screenHeightPixels: Int,
    val screenHeightPoints: Double,
    val screenWidthPixels: Int,
    val screenWidthPoints: Double,
    val systemName: String,
    val systemVersion: String,
)

/** A display cutout, as fractions 0 to 1 of the upright screen: [x, y, w, h] rectangles, and its outline (API 31+). */
@Serializable
data class Cutout(val path: String? = null, val rects: List<List<Double>>)

@Serializable
data class UdpOffer(val port: Int, val salt: String, val sessionId: Long)

@Serializable
data class VideoFeedback(val channel: Int, val lossPercent: Double, val received: Int)

@Serializable
data class CameraCommand(val on: Boolean, val position: String? = null)

@Serializable
data class CameraStatus(val error: String? = null, val on: Boolean, val position: String)

/** `to`: device to Mac, deliver to that device (the Mac relays it). `from`/`fromName`: who sent it, when not the other end. */
@Serializable
data class FileBegin(
    val contentType: String? = null,
    val from: String? = null,
    val fromName: String? = null,
    val name: String,
    val size: Long,
    val to: String? = null,
    val transferId: Long,
)

@Serializable
data class FileEnd(val transferId: Long)

@Serializable
data class FileAck(val error: String? = null, val ok: Boolean, val savedName: String? = null, val transferId: Long)

@Serializable
data class PointValue(val x: Double, val y: Double)

/** A camera change from the Mac; only the fields set apply. Android applies lens, zoom, torch, focus and exposure. */
@Serializable
data class CameraSettings(
    val exposureBias: Double? = null,
    val exposurePoint: PointValue? = null,
    val focusPoint: PointValue? = null,
    val lens: String? = null,
    val torchLevel: Double? = null,
    val zoom: Double? = null,
) {
    val isEmpty: Boolean get() = this == CameraSettings()
}

/** What the camera can do now. Every field the Mac's decoder needs is present; iOS-only features are false. */
@Serializable
data class CameraCapabilities(
    val backgroundReplacementActive: Boolean = false,
    val centerStage: Boolean = false,
    val centerStageSupported: Boolean = false,
    val cinematic: Boolean = false,
    val cinematicSupported: Boolean = false,
    val colorSpace: String = "sRGB",
    val colorSpaces: List<String> = listOf("sRGB"),
    val error: String? = null,
    val exposureBias: Double = 0.0,
    val exposureMode: String = "auto",
    val exposureOffset: Double = 0.0,
    val exposurePointSupported: Boolean = false,
    val focusExposureLocked: Boolean = false,
    val focusMode: String = "auto",
    val focusPointSupported: Boolean = false,
    val frameRate: Int = 30,
    val frameRates: List<Int> = listOf(30),
    val hdr: Boolean = false,
    val hdrSupported: Boolean = false,
    val iso: Double = 0.0,
    val lens: String = "front",
    val lensPosition: Double = 0.0,
    val lenses: List<String> = emptyList(),
    val manualExposureSupported: Boolean = false,
    val manualFocusSupported: Boolean = false,
    val manualWhiteBalanceSupported: Boolean = false,
    val maxExposureBias: Double = 0.0,
    val maxISO: Double = 0.0,
    val maxShutter: Double = 0.0,
    val maxZoom: Double = 1.0,
    val minExposureBias: Double = 0.0,
    val minISO: Double = 0.0,
    val minShutter: Double = 0.0,
    val minZoom: Double = 1.0,
    val on: Boolean = false,
    val portraitEffectActive: Boolean = false,
    val reactionsEnabled: Boolean = false,
    val resolution: String = "720p",
    val resolutions: List<String> = listOf("720p"),
    val shutter: Double = 0.0,
    val stabilization: String = "off",
    val stabilizationModes: List<String> = emptyList(),
    val studioLightActive: Boolean = false,
    val temperature: Double = 0.0,
    val tint: Double = 0.0,
    val torchLevel: Double = 0.0,
    val torchSupported: Boolean = false,
    val whiteBalanceLocked: Boolean = false,
    val whiteBalanceMode: String = "auto",
    val zoom: Double = 1.0,
    val zoomSwitchOvers: List<Double> = emptyList(),
)

/** Ping payload is the sender's clock (µs); a pong echoes it and adds this device's clock. */
object PingPayload {
    fun ping(nowMicros: Long): ByteArray = ByteWriter(8).u64(nowMicros).toByteArray()

    fun pong(ping: ByteArray, nowMicros: Long): ByteArray =
        ByteWriter(16).bytes(ping, 0, minOf(8, ping.size)).u64(nowMicros).toByteArray()
}

/** The device clock for pts, pongs and UDP capture times: monotonic, µs (same clock MediaCodec uses for surfaces). */
object MonoClock {
    fun nowMicros(): Long = System.nanoTime() / 1000
}

// Device-to-device files (docs/file-sharing.md).

/** Another device as the Mac describes it; `family` is "iphone", "ipad" or "android". */
@Serializable
data class PeerInfo(val family: String, val id: String, val name: String, val away: Boolean? = null)

/** Mac to sender: the target is away and the Mac holds this transfer (`waiting`), or it is back and the file goes on. */
@Serializable
data class FileWait(val message: String? = null, val transferId: Long, val waiting: Boolean)

/** Mac to device: the other devices connected to the Mac now. */
@Serializable
data class PeerList(val peers: List<PeerInfo>)

/** The secret this device shares with one other paired device (base64 of 32 bytes). */
@Serializable
data class PeerCredential(val family: String, val id: String, val name: String, val secret: String)

/** Mac to device: every other paired device with its secret; replaces the old list (missing = forgotten). */
@Serializable
data class PeerCredentials(val peers: List<PeerCredential>)

@Serializable
data class PeerHello(val deviceId: String, val deviceName: String, val nonce: String, val protocolVersion: Int = MirrorProtocol.VERSION)

@Serializable
data class PeerHelloReply(
    val deviceId: String? = null,
    val deviceName: String? = null,
    val error: String? = null,
    val nonce: String? = null,
    val ok: Boolean,
    val proof: String? = null,
)

@Serializable
data class PeerAuth(val proof: String)

/** A link (`kind` "link", `text` is the URL) or plain text ("text"); answered with [FileAck] for `itemId`. */
@Serializable
data class ShareItem(
    val from: String? = null,
    val fromName: String? = null,
    val itemId: Long,
    val kind: String,
    val text: String,
    val title: String? = null,
    val to: String? = null,
)
