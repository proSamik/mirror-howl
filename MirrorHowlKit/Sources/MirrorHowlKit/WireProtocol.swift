import Foundation

/// Mirror Howl wire protocol, version 1. See docs/protocol.md.
///
/// Every message is one frame:
///
///     +----------------+--------+---------+-----------------+
///     | length (u32 BE)| type u8| chan u8 | payload ...     |
///     +----------------+--------+---------+-----------------+
///
/// `length` counts the type byte, the channel byte and the payload (so it is payload.count + 2).
public enum MirrorProtocol {
    public static let version = 1
    /// Optional features this build understands, sent in `AuthResult.features`: Android control (0x60 to 0x67).
    public static let features: [String] = ["androidControl", featureFileRelay, featureItems, featureHold]
    /// `AuthResult` feature: the Mac sends `peerList` and `peerCredentials`, and relays files tagged with `FileBegin.to`.
    public static let featureFileRelay = "fileRelay"
    /// `Hello` feature: this device app reads `peerList` and `peerCredentials` (older Android apps close on unknown types).
    public static let featurePeers = "peers"
    /// `Hello` and `AuthResult` feature: this side understands `shareItem` (a link or text, like AirDrop).
    public static let featureItems = "items"
    /// `Hello` (device app, share extension) and `AuthResult` feature: the Mac holds files, links and texts for a paired
    /// device whose app is not connected (`PeerInfo.away`, `fileWait`; docs/file-sharing.md, "Waiting for a device").
    public static let featureHold = "hold"
    /// `Hello` feature of the broadcast extension: it shows a notification for `itemWaiting`.
    public static let featureItemWaiting = "itemWaiting"
    /// Bonjour service type a paired device advertises while it can take files directly from another device.
    public static let peerBonjourType = "_mirrorhowl-peer._tcp"
    /// Bonjour service type the Mac advertises and the iPad browses.
    public static let bonjourType = "_devmirror._tcp"
    /// Largest frame we accept (a 1080p keyframe is far smaller).
    public static let maxFrameLength = 8 * 1024 * 1024
    /// The Mac's listener port when it is free (devices remember it with the address); else any free port.
    public static let defaultListenerPort: UInt16 = 48301
    /// A device's direct-sharing listener port when it is free (so a peer's cached address stays right); else any.
    public static let defaultPeerPort: UInt16 = 48302
    /// Default port of the MCP server inside the Mac app (bound to 127.0.0.1).
    public static let defaultMCPPort: UInt16 = 48300
    /// Largest file that can be sent either way.
    public static let maxFileSize: Int64 = 2 * 1024 * 1024 * 1024
    /// File data is sent in chunks of this size.
    public static let fileChunkSize = 256 * 1024
}

/// Logical stream inside one TCP connection.
public enum Channel: UInt8, Sendable, CaseIterable {
    case control = 0
    case screen = 1
    case camera = 2
    /// File transfers, both ways, on the app's connection.
    case file = 3
}

public enum MessageType: UInt8, Sendable, CaseIterable {
    /// iPad → Mac, JSON `Hello`. First message on every connection that already has a token.
    case hello = 0x01
    /// iPad → Mac, JSON `PairRequest`. First message when the iPad is not paired yet.
    case pairRequest = 0x02
    /// Mac → iPad, JSON `PairResult`.
    case pairResult = 0x03
    /// Mac → iPad, JSON `AuthResult`, the answer to `hello`.
    case authResult = 0x04
    /// Device → Mac, JSON `PairApprovalRequest`: pair by approval (no typed code); the Mac answers `pairChallenge`,
    /// asks its user, then sends `pairResult`. See ApprovalPairing.
    case pairApprovalRequest = 0x05
    /// The side asked to pair → the side that asked, JSON `PairChallenge`: its nonce, so both can show the number.
    case pairChallenge = 0x06
    /// Mac → device (to the device's own `_mirrorhowl-dev._tcp` listener), JSON `PairInvite`: the Mac asks to pair.
    case pairInvite = 0x07
    /// Device → Mac, JSON `PairDecision`: the device's user allowed or refused the Mac's invite.
    case pairDecision = 0x08
    /// iPad → Mac, binary `VideoConfig` (SPS/PPS). Sent before the first frame and whenever they change.
    case videoConfig = 0x10
    /// iPad → Mac, binary `VideoFrame` (AVCC NAL units).
    case videoFrame = 0x11
    /// Device → Mac, binary `AudioFrame` on the screen channel: the device's sound, only while the Mac asked for it.
    case audioFrame = 0x12
    /// Mac → device, JSON `AudioCommand`: start or stop sending the device's sound. Only to a connection whose `Hello`
    /// lists `MirrorProtocol.featureDeviceAudio`.
    case audioCommand = 0x13
    /// Device → Mac, JSON `AudioStatus`: sound on or off, with the reason when it could not start.
    case audioStatus = 0x14
    /// iPad → Mac, JSON `DeviceInfo`.
    case deviceInfo = 0x20
    /// Either way, 8-byte payload (sender's clock in microseconds, u64 BE).
    case ping = 0x30
    /// Echo of a ping payload.
    case pong = 0x31
    /// Either way, JSON `Goodbye`. The sender closes the connection after it.
    case goodbye = 0x40
    /// Mac → broadcast extension, JSON `Goodbye`: stop sharing the screen (the extension ends the broadcast).
    case stopBroadcast = 0x41
    /// Mac → iPad app, JSON `CameraCommand`: turn the camera on or off.
    case cameraCommand = 0x42
    /// iPad app → Mac, JSON `CameraStatus`: the camera state after a command or a change on the iPad.
    case cameraStatus = 0x43
    /// Mac → device, no payload: send the video config and a keyframe again on this frame's channel
    /// (the Mac connected or relaunched mid-stream and cannot decode until it has them).
    case requestKeyframe = 0x44
    /// Device → Mac, JSON `CameraCapabilities`: what the active camera can do and its current state.
    case cameraCapabilities = 0x45
    /// Mac → device, JSON `CameraSettings`: change the camera. The device answers with `cameraCapabilities`.
    case cameraSettings = 0x46
    /// Mac → device, JSON `ConnectionPreference`: the Connection setting changed (direct peer-to-peer or the router).
    case connectionMode = 0x47
    /// Mac → device, JSON `UDPOffer`: send video over UDP to this port, signed with a key from the token and this salt.
    case udpOffer = 0x48
    /// Mac → device, no payload: a signed datagram arrived, so UDP works; send video over it.
    case udpReady = 0x49
    /// Mac → device, JSON `VideoFeedback`, every second while video comes over UDP: loss for the bit rate.
    case videoFeedback = 0x4A
    /// Broadcast extension → Mac, JSON `ExtensionStatus`: paused or resumed by ReplayKit (the device locked), and its
    /// memory every 5 s (the extension is killed near 50 MB).
    case extensionStatus = 0x4B
    /// Mac → device app, no payload: open the broadcast picker (the system's Start Sharing sheet). The app must be in
    /// front; the Mac brings it there first.
    case openBroadcastPicker = 0x4C
    /// Device app → Mac, JSON `AppState`: the app came to the front or left it.
    case appState = 0x4D
    /// Device app → Mac, no payload: the user tapped Start Sharing in the app, which is opening the system sheet; the Mac
    /// taps the sheet's Start Sharing with fast touch when it can (the user taps it otherwise).
    case confirmBroadcastSheet = 0x4E
    /// Device app → Mac, JSON `SheetFrame`: the system sharing sheet the app opened is up (sent as soon as the app
    /// becomes inactive), within this frame (screen points, as the screen is held; the whole screen from iOS). The Mac
    /// taps its Start button at once where it found it before on this model, instead of waiting for a screenshot.
    case broadcastSheetShown = 0x4F
    /// Mac → Android app, binary `AndroidTouch` (10 bytes): live touch from the mirror window. See docs/android.md.
    case touch = 0x60
    /// Mac → Android app, JSON `AndroidGesture`: a whole gesture; answered with `controlResult`.
    case gesture = 0x61
    /// Mac → Android app, JSON `AndroidGlobalAction`: home, back, recents...; answered with `controlResult`.
    case globalAction = 0x62
    /// Mac → Android app, JSON `AndroidInputText`: type into the focused field; answered with `controlResult`.
    case inputText = 0x63
    /// Mac → Android app, JSON `AndroidTreeRequest`; answered with `uiTree`.
    case getUITree = 0x64
    /// Android app → Mac, JSON `AndroidControlResult`.
    case controlResult = 0x65
    /// Android app → Mac, JSON `AndroidUITree`.
    case uiTree = 0x66
    /// Android app → Mac, JSON `AndroidControlState`: control (accessibility) on or off, sharing on or off.
    case controlState = 0x67
    /// Either way, JSON `FileBegin`: a file is coming.
    case fileBegin = 0x50
    /// Either way, binary: u32 transfer id, then file bytes.
    case fileChunk = 0x51
    /// Either way, JSON `FileEnd`: all chunks were sent.
    case fileEnd = 0x52
    /// Receiver → sender, JSON `FileAck`: saved or failed.
    case fileAck = 0x53
    /// Sender → receiver, JSON `FileEnd`: the sender gave up, delete the partial file.
    case fileCancel = 0x54
    /// Mac → device app or share extension, JSON `PeerList`: the other devices connected to the Mac now (file relay).
    case peerList = 0x55
    /// Mac → device app, JSON `PeerCredentials`: every other paired device with a per-pair secret, for direct sharing.
    /// The whole list each time: a device that is missing was forgotten on the Mac.
    case peerCredentials = 0x56
    /// Direct link, initiator → responder, JSON `PeerHello`. See docs/file-sharing.md.
    case peerHello = 0x57
    /// Direct link, responder → initiator, JSON `PeerHelloReply`: its nonce and proof that it holds the pair's secret.
    case peerHelloReply = 0x58
    /// Direct link, initiator → responder, JSON `PeerAuth`: the initiator's proof. Every later frame is `sealed`.
    case peerAuth = 0x59
    /// Direct link, both ways after `peerAuth`: one whole frame encrypted with AES-256-GCM (`FrameSealer`).
    case sealed = 0x5A
    /// Either way on channel 3 (and relayed or direct like files), JSON `ShareItem`: a link or some text. Answered with
    /// `fileAck` for its `itemId`. Sent only to a side that listed `MirrorProtocol.featureItems`.
    case shareItem = 0x5B
    /// Mac → sender (device app or share extension), JSON `FileWait`: the target is away, so the Mac holds this file,
    /// link or text (`waiting: true`), or the target came back and the file goes on (`waiting: false`). Sent only to a
    /// side that listed `MirrorProtocol.featureHold`.
    case fileWait = 0x5C
    /// Mac → broadcast extension, JSON `ItemWaiting`: the Mac holds something for this device while its app is closed;
    /// the extension shows a notification. Sent only to a side that listed `MirrorProtocol.featureItemWaiting`.
    case itemWaiting = 0x5D
}

/// One decoded frame.
public struct Frame: Sendable, Equatable {
    public var type: MessageType
    public var channel: Channel
    public var payload: Data

    public init(type: MessageType, channel: Channel = .control, payload: Data = Data()) {
        self.type = type
        self.channel = channel
        self.payload = payload
    }

    /// The bytes to put on the wire.
    public func encoded() -> Data {
        var out = Data(capacity: payload.count + 6)
        out.appendUInt32(UInt32(payload.count + 2))
        out.append(type.rawValue)
        out.append(channel.rawValue)
        out.append(payload)
        return out
    }

    /// A frame whose payload is a JSON-encoded message.
    public static func json<T: Encodable>(_ type: MessageType, _ value: T, channel: Channel = .control) -> Frame {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Frame(type: type, channel: channel, payload: (try? encoder.encode(value)) ?? Data("{}".utf8))
    }

    public func decodeJSON<T: Decodable>(_: T.Type) throws -> T {
        try JSONDecoder().decode(T.self, from: payload)
    }
}

public enum ProtocolError: Error, Equatable, Sendable, LocalizedError {
    case frameTooLarge(Int)
    case frameTooShort
    case unknownType(UInt8)
    case unknownChannel(UInt8)
    case truncatedPayload(String)

    public var errorDescription: String? {
        switch self {
        case .frameTooLarge(let n): return "Frame of \(n) bytes is larger than the limit."
        case .frameTooShort: return "Frame is shorter than its header."
        case .unknownType(let t): return "Unknown message type \(t)."
        case .unknownChannel(let c): return "Unknown channel \(c)."
        case .truncatedPayload(let what): return "The \(what) payload is cut short."
        }
    }
}

/// Splits a TCP byte stream into frames. Feed it whatever arrived; it keeps the leftover bytes.
public struct FrameParser: Sendable {
    private var buffer = Data()
    /// After the peer is trusted: skip frames of unknown types or channels (a newer app, e.g. Android's control
    /// messages) instead of failing, so the connection stays up. Before that, anything unknown is an error.
    public var skipsUnknown = false
    /// Unknown type bytes skipped so far (each once), for a log line.
    public private(set) var skippedTypes: Set<UInt8> = []
    public init() {}

    /// Number of bytes waiting for the rest of their frame.
    public var pendingByteCount: Int { buffer.count }

    public mutating func append(_ data: Data) throws -> [Frame] {
        buffer.append(data)
        var frames: [Frame] = []
        while buffer.count >= 4 {
            let start = buffer.startIndex
            let length = Int(buffer.readUInt32(at: start))
            guard length <= MirrorProtocol.maxFrameLength else { buffer.removeAll(); throw ProtocolError.frameTooLarge(length) }
            guard length >= 2 else { buffer.removeAll(); throw ProtocolError.frameTooShort }
            guard buffer.count >= 4 + length else { break }
            let typeByte = buffer[start + 4]
            let channelByte = buffer[start + 5]
            let payload = Data(buffer[(start + 6)..<(start + 4 + length)])
            buffer = Data(buffer[(start + 4 + length)...])
            guard let type = MessageType(rawValue: typeByte), let channel = Channel(rawValue: channelByte) else {
                guard skipsUnknown else {
                    throw MessageType(rawValue: typeByte) == nil ? ProtocolError.unknownType(typeByte) : ProtocolError.unknownChannel(channelByte)
                }
                skippedTypes.insert(typeByte)
                continue
            }
            frames.append(Frame(type: type, channel: channel, payload: payload))
        }
        return frames
    }
}

// MARK: - JSON messages

/// Which part of the iPad app opened the connection.
public enum PeerRole: String, Codable, Sendable {
    /// The host app (pairing, camera).
    case app
    /// The broadcast upload extension (screen).
    case broadcast
    /// The share extension: a short connection that only sends files (channel 3), next to the app's own.
    case share
}

public struct Hello: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var deviceId: String
    public var deviceName: String
    public var token: String
    public var role: PeerRole
    /// What this device app understands beyond protocol version 1 (`MirrorProtocol.featurePeers`). Missing: none.
    public var features: [String]?

    public init(protocolVersion: Int = MirrorProtocol.version, deviceId: String, deviceName: String, token: String, role: PeerRole,
                features: [String]? = nil) {
        self.protocolVersion = protocolVersion
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.token = token
        self.role = role
        self.features = features
    }
}

public struct PairRequest: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var deviceId: String
    public var deviceName: String
    public var code: String

    public init(protocolVersion: Int = MirrorProtocol.version, deviceId: String, deviceName: String, code: String) {
        self.protocolVersion = protocolVersion
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.code = code
    }
}

public struct PairResult: Codable, Sendable, Equatable {
    public var ok: Bool
    public var token: String?
    public var macName: String?
    public var error: String?
    /// As in `AuthResult`: a pairing connection stays open as the app's, so it says what the Mac supports too.
    public var features: [String]?

    public init(ok: Bool, token: String? = nil, macName: String? = nil, error: String? = nil, features: [String]? = nil) {
        self.ok = ok
        self.token = token
        self.macName = macName
        self.error = error
        self.features = features
    }
}

public struct AuthResult: Codable, Sendable, Equatable {
    public var ok: Bool
    public var macName: String?
    public var error: String?
    /// The Mac's Connection setting, so the device knows which path to use (nil from older Macs: direct).
    public var connection: ConnectionMode?
    /// What this Mac supports beyond protocol version 1, so a device sends optional messages only when they are
    /// understood (for example "androidControl" for Android's 0x60 to 0x67). Empty or missing: none.
    public var features: [String]?

    public init(ok: Bool, macName: String? = nil, error: String? = nil, connection: ConnectionMode? = nil, features: [String]? = nil) {
        self.ok = ok
        self.macName = macName
        self.error = error
        self.connection = connection
        self.features = features
    }
}

/// How the device reaches the Mac: peer-to-peer Wi-Fi (AWDL, like Continuity and iPhone Mirroring) or through the
/// Wi-Fi router. Direct avoids the router's extra hop and the iPhone's Wi-Fi power save, which made video jitter.
public enum ConnectionMode: String, Codable, Sendable, CaseIterable {
    case direct, router

    public var title: String { self == .direct ? "Direct (recommended)" : "Router" }
}

/// Whether the device app is in front (not in the background; a system sheet or alert over it still counts), so the
/// Mac knows whether to go back to another app after it brought this one forward.
public struct AppState: Codable, Sendable, Equatable {
    public var inFront: Bool
    /// The device's broadcast is running (it may be reconnecting after the Mac app restarted). Missing from older apps.
    public var sharing: Bool?
    /// iPhone and iPad: the system volume, 0...1, read while the app is in front (the broadcast extension cannot read
    /// it). The Mac keeps the device silent while it plays its sound and puts this level back afterwards. Missing
    /// from older apps and while the app is in the background.
    public var volume: Double?
    public init(inFront: Bool, sharing: Bool? = nil, volume: Double? = nil) {
        self.inFront = inFront
        self.sharing = sharing
        self.volume = volume
    }
}

public struct ExtensionStatus: Codable, Sendable, Equatable {
    public var paused: Bool?
    public var memoryMB: Int?
    public var peakMB: Int?
    /// Sound runs the system handed the extension (`audioApp`) and runs sent to the Mac, since the broadcast started.
    /// For the log: tells "nothing plays" apart from "sound is not sent". Nil from older apps.
    public var soundIn: Int?
    public var soundOut: Int?
    /// How old the system's sound runs were when the extension got them (their capture time against the clock), the
    /// highest since the last report, ms.
    public var soundAgeMs: Int?
    public init(paused: Bool? = nil, memoryMB: Int? = nil, peakMB: Int? = nil, soundIn: Int? = nil, soundOut: Int? = nil,
                soundAgeMs: Int? = nil) {
        self.paused = paused
        self.memoryMB = memoryMB
        self.peakMB = peakMB
        self.soundIn = soundIn
        self.soundOut = soundOut
        self.soundAgeMs = soundAgeMs
    }
}

public struct ConnectionPreference: Codable, Sendable, Equatable {
    public var mode: ConnectionMode
    public init(mode: ConnectionMode) { self.mode = mode }
}

public enum CameraPosition: String, Codable, Sendable, CaseIterable {
    case front, back
}

public struct CameraCommand: Codable, Sendable, Equatable {
    public var on: Bool
    public var position: CameraPosition?
    public init(on: Bool, position: CameraPosition? = nil) { self.on = on; self.position = position }
}

public struct CameraStatus: Codable, Sendable, Equatable {
    public var on: Bool
    public var position: CameraPosition
    public var error: String?
    public init(on: Bool, position: CameraPosition, error: String? = nil) { self.on = on; self.position = position; self.error = error }
}

public struct Goodbye: Codable, Sendable, Equatable {
    public var reason: String
    public init(reason: String) { self.reason = reason }
}

/// Screen geometry and identity. Sizes are for the screen held in its natural (portrait) orientation;
/// `orientation` says how it is held now.
public struct DeviceInfo: Codable, Sendable, Equatable {
    public var deviceId: String
    public var name: String
    public var model: String
    public var systemName: String
    public var systemVersion: String
    public var screenWidthPoints: Double
    public var screenHeightPoints: Double
    public var screenWidthPixels: Int
    public var screenHeightPixels: Int
    public var scale: Double
    public var orientation: DeviceOrientation
    /// Bundle id of the device app, so the Mac can bring it to the front.
    public var appBundleId: String?
    /// iphone or ipad. Older apps do not send it; use `family` to read it.
    public var deviceFamily: DeviceFamily?
    /// The screen's real corner radius in points (from the device), so the Mac draws the exact shape.
    public var displayCornerRadius: Double?
    /// Android: each corner's radius in dp, [top left, top right, bottom right, bottom left].
    public var cornerRadii: [Double]?
    /// Android: the notch or punch hole, in fractions of the upright screen.
    public var cutout: DisplayCutout?

    /// The family, from `deviceFamily` or else the model identifier.
    public var family: DeviceFamily { deviceFamily ?? DeviceFamily(model: model) }

    public init(deviceId: String, name: String, model: String, systemName: String, systemVersion: String,
                screenWidthPoints: Double, screenHeightPoints: Double, screenWidthPixels: Int, screenHeightPixels: Int,
                scale: Double, orientation: DeviceOrientation, appBundleId: String? = nil,
                deviceFamily: DeviceFamily? = nil, displayCornerRadius: Double? = nil) {
        self.deviceId = deviceId
        self.name = name
        self.model = model
        self.systemName = systemName
        self.systemVersion = systemVersion
        self.screenWidthPoints = screenWidthPoints
        self.screenHeightPoints = screenHeightPoints
        self.screenWidthPixels = screenWidthPixels
        self.screenHeightPixels = screenHeightPixels
        self.scale = scale
        self.orientation = orientation
        self.appBundleId = appBundleId
        self.deviceFamily = deviceFamily
        self.displayCornerRadius = displayCornerRadius
    }
}

/// An Android display cutout (docs/android.md): `rects` are [x, y, w, h] in fractions 0 to 1 of the upright screen;
/// `path` is its outline as an SVG path in the same units (Android 12+).
public struct DisplayCutout: Codable, Sendable, Equatable {
    public var rects: [[Double]]?
    public var path: String?
    public init(rects: [[Double]]? = nil, path: String? = nil) { self.rects = rects; self.path = path }

    /// The rects in the picture as it is shown now: the phone turned counter-clockwise (`.left`, top on the left) or
    /// clockwise (`.right`) moves the top edge to that side.
    public func rects(turned orientation: DeviceOrientation) -> [(x: Double, y: Double, w: Double, h: Double)] {
        (rects ?? []).compactMap { r in
            guard r.count == 4 else { return nil }
            let (x, y, w, h) = (r[0], r[1], r[2], r[3])
            switch orientation {
            case .up: return (x, y, w, h)
            case .down: return (1 - x - w, 1 - y - h, w, h)
            case .left: return (y, 1 - x - w, h, w)
            case .right: return (1 - y - h, x, h, w)
            }
        }
    }
}

/// iPhone or iPad. Decides the frame drawn on the Mac, the gestures and the wording ("your iPhone").
public enum DeviceFamily: String, Codable, Sendable, CaseIterable {
    /// Android phones and tablets: mirrored and controlled through the app's accessibility service (no CoreDevice).
    case iphone, ipad, android

    /// From a model identifier ("iPhone17,3", "iPad16,3"). iPad when unknown.
    public init(model: String) {
        self = model.hasPrefix("iPhone") ? .iphone : .ipad
    }

    /// "iPhone" or "iPad".
    public var name: String {
        switch self {
        case .iphone: "iPhone"
        case .ipad: "iPad"
        case .android: "Android"
        }
    }
    /// SF Symbol for lists (a generic phone for Android: Apple's device symbols are for Apple devices).
    public var symbol: String {
        switch self {
        case .iphone: "iphone"
        case .ipad: "ipad"
        case .android: "smartphone"
        }
    }
    /// Apple devices get fast touch (CoreDevice) and the webcam today.
    public var isApple: Bool { self != .android }

    /// Where the device app saved a file sent from the Mac, for messages ("It is in ..."). Android keeps them in
    /// Download/Mirror Howl (MediaStore), iPhone and iPad in the app's Received folder.
    public func savedFileLocation(_ name: String) -> String {
        switch self {
        case .iphone, .ipad: "It is in Files, On My \(self.name), Mirror Howl, Received, as \(name)."
        case .android: "It is in Download/Mirror Howl, as \(name), and in the Received list of the Mirror Howl app."
        }
    }
}

/// How the screen content must be rotated to look upright. Same raw values as `CGImagePropertyOrientation`
/// for the four rotations, which is what ReplayKit attaches to each sample buffer.
public enum DeviceOrientation: UInt8, Codable, Sendable, CaseIterable {
    /// Upright, no rotation.
    case up = 1
    /// Upside down (180 degrees).
    case down = 3
    /// The image must be rotated 90 degrees counter-clockwise to look upright.
    case left = 8
    /// The image must be rotated 90 degrees clockwise to look upright.
    case right = 6

    public var isLandscape: Bool { self == .left || self == .right }

    /// The same picture turned half a turn.
    public var halfTurned: DeviceOrientation {
        switch self {
        case .up: return .down
        case .down: return .up
        case .left: return .right
        case .right: return .left
        }
    }

    public init(cgOrientationRawValue raw: UInt32) {
        switch raw {
        case 3, 4: self = .down
        case 5, 8: self = .left
        case 6, 7: self = .right
        default: self = .up
        }
    }
}

// MARK: - Binary messages

public enum VideoCodec: UInt8, Sendable, Equatable {
    case h264 = 0
    case hevc = 1
}

/// Parameter sets without start codes: H.264 SPS then PPS; HEVC VPS, SPS, PPS.
public struct VideoConfig: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var parameterSets: [Data]
    public var codec: VideoCodec

    public init(width: Int, height: Int, parameterSets: [Data], codec: VideoCodec = .h264) {
        self.width = width
        self.height = height
        self.parameterSets = parameterSets
        self.codec = codec
    }

    /// u32 width, u32 height, u8 count, then (u16 length, bytes) per parameter set, then u8 codec (0 H.264, 1 HEVC).
    /// The codec byte is last so older readers, which stop after the sets, still work for H.264.
    public func encoded() -> Data {
        var out = Data()
        out.appendUInt32(UInt32(width))
        out.appendUInt32(UInt32(height))
        out.append(UInt8(parameterSets.count))
        for set in parameterSets {
            out.appendUInt16(UInt16(set.count))
            out.append(set)
        }
        out.append(codec.rawValue)
        return out
    }

    public init(decoding data: Data) throws {
        var r = ByteReader(data)
        guard let w = r.uint32(), let h = r.uint32(), let count = r.uint8() else { throw ProtocolError.truncatedPayload("video config") }
        var sets: [Data] = []
        for _ in 0..<count {
            guard let len = r.uint16(), let bytes = r.bytes(Int(len)) else { throw ProtocolError.truncatedPayload("video config") }
            sets.append(bytes)
        }
        let codec = r.uint8().flatMap(VideoCodec.init(rawValue:)) ?? .h264
        self.init(width: Int(w), height: Int(h), parameterSets: sets, codec: codec)
    }

    public func frame(channel: Channel) -> Frame { Frame(type: .videoConfig, channel: channel, payload: encoded()) }
}

/// One encoded picture. `data` is AVCC: each NAL unit is preceded by its 4-byte big-endian length.
public struct VideoFrame: Sendable, Equatable {
    public var ptsMicroseconds: UInt64
    public var isKeyframe: Bool
    public var orientation: DeviceOrientation
    public var data: Data
    /// The still screen's last frame sent again sharper (not a new picture): left out of latency figures.
    public var isRefresh: Bool

    public init(ptsMicroseconds: UInt64, isKeyframe: Bool, orientation: DeviceOrientation = .up, data: Data, isRefresh: Bool = false) {
        self.ptsMicroseconds = ptsMicroseconds
        self.isKeyframe = isKeyframe
        self.orientation = orientation
        self.data = data
        self.isRefresh = isRefresh
    }

    /// u64 pts (microseconds), u8 flags (bit 0 = keyframe, bit 1 = refresh), u8 orientation, then the AVCC bytes.
    public func encoded() -> Data {
        var out = Data(capacity: data.count + 10)
        out.appendUInt64(ptsMicroseconds)
        out.append((isKeyframe ? 1 : 0) | (isRefresh ? 2 : 0))
        out.append(orientation.rawValue)
        out.append(data)
        return out
    }

    public init(decoding payload: Data) throws {
        var r = ByteReader(payload)
        guard let pts = r.uint64(), let flags = r.uint8(), let o = r.uint8() else { throw ProtocolError.truncatedPayload("video frame") }
        self.init(ptsMicroseconds: pts, isKeyframe: flags & 1 == 1, orientation: DeviceOrientation(rawValue: o) ?? .up, data: r.rest(),
                  isRefresh: flags & 2 == 2)
    }

    public func frame(channel: Channel) -> Frame { Frame(type: .videoFrame, channel: channel, payload: encoded()) }
}

// MARK: - AVCC / Annex B helpers

public enum NALUnits {
    /// Splits AVCC data (4-byte big-endian length prefixes) into NAL units.
    public static func splitAVCC(_ data: Data) -> [Data] {
        var units: [Data] = []
        var r = ByteReader(data)
        while let len = r.uint32() {
            guard let unit = r.bytes(Int(len)) else { break }
            units.append(unit)
        }
        return units
    }

    /// Joins NAL units into AVCC data.
    public static func joinAVCC(_ units: [Data]) -> Data {
        var out = Data()
        for u in units { out.appendUInt32(UInt32(u.count)); out.append(u) }
        return out
    }

    /// H.264 NAL unit type (low 5 bits of the first byte). 5 = IDR slice, 7 = SPS, 8 = PPS.
    public static func type(of unit: Data) -> UInt8? { unit.first.map { $0 & 0x1F } }
}

// MARK: - Byte helpers

extension Data {
    mutating func appendUInt16(_ v: UInt16) { append(UInt8(v >> 8)); append(UInt8(v & 0xFF)) }
    mutating func appendUInt32(_ v: UInt32) { for shift in stride(from: 24, through: 0, by: -8) { append(UInt8((v >> UInt32(shift)) & 0xFF)) } }
    mutating func appendUInt64(_ v: UInt64) { for shift in stride(from: 56, through: 0, by: -8) { append(UInt8((v >> UInt64(shift)) & 0xFF)) } }

    func readUInt32(at i: Index) -> UInt32 {
        (UInt32(self[i]) << 24) | (UInt32(self[i + 1]) << 16) | (UInt32(self[i + 2]) << 8) | UInt32(self[i + 3])
    }
}

struct ByteReader {
    private let data: Data
    private var offset: Int

    init(_ data: Data) { self.data = data; self.offset = data.startIndex }

    private mutating func take(_ n: Int) -> Data? {
        guard n >= 0, offset + n <= data.endIndex else { return nil }
        defer { offset += n }
        return data[offset..<(offset + n)]
    }

    mutating func uint8() -> UInt8? { take(1)?.first }
    mutating func uint16() -> UInt16? { take(2).map { $0.reduce(0) { ($0 << 8) | UInt16($1) } } }
    mutating func uint32() -> UInt32? { take(4).map { $0.reduce(0) { ($0 << 8) | UInt32($1) } } }
    mutating func uint64() -> UInt64? { take(8).map { $0.reduce(0) { ($0 << 8) | UInt64($1) } } }
    mutating func bytes(_ n: Int) -> Data? { take(n).map { Data($0) } }
    mutating func rest() -> Data { defer { offset = data.endIndex }; return Data(data[offset...]) }
}
