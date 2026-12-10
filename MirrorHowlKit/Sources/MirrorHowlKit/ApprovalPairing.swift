import CryptoKit
import Foundation
import Security

// Pairing by approval, like Bluetooth numeric comparison: either side starts, both screens show the same 6-digit
// number made from both sides' random nonces, and the user allows it on the side that was asked. The typed code
// (PairRequest) stays as the fallback. See docs/protocol.md, "Pairing by approval".

/// Device → Mac: pair with me (the device's user picked this Mac).
public struct PairApprovalRequest: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var deviceId: String
    public var deviceName: String
    /// "iphone", "ipad" or "android".
    public var deviceFamily: String?
    public var model: String?
    /// 16 random bytes, base64.
    public var nonce: String

    public init(protocolVersion: Int = MirrorProtocol.version, deviceId: String, deviceName: String, deviceFamily: String?,
                model: String?, nonce: String) {
        self.protocolVersion = protocolVersion
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.deviceFamily = deviceFamily
        self.model = model
        self.nonce = nonce
    }
}

/// The answering side's nonce (16 random bytes, base64).
public struct PairChallenge: Codable, Sendable, Equatable {
    public var nonce: String
    public init(nonce: String) { self.nonce = nonce }
}

/// Mac → device: the Mac's user clicked Pair on this device.
public struct PairInvite: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var macName: String
    /// The Mac's `_devmirror._tcp` service name, where the device connects after pairing.
    public var serviceName: String
    public var nonce: String

    public init(protocolVersion: Int = MirrorProtocol.version, macName: String, serviceName: String, nonce: String) {
        self.protocolVersion = protocolVersion
        self.macName = macName
        self.serviceName = serviceName
        self.nonce = nonce
    }
}

/// Device → Mac: the answer to an invite. With `allow` the device says who it is; the Mac then sends `pairResult`.
public struct PairDecision: Codable, Sendable, Equatable {
    public var allow: Bool
    public var deviceId: String?
    public var deviceName: String?
    public var deviceFamily: String?
    public var model: String?

    public init(allow: Bool, deviceId: String? = nil, deviceName: String? = nil, deviceFamily: String? = nil, model: String? = nil) {
        self.allow = allow
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.deviceFamily = deviceFamily
        self.model = model
    }
}

public enum ApprovalPairing {
    /// Bonjour type a device app advertises while it is open and not paired, so Macs can list it as available.
    public static let deviceServiceType = "_mirrorhowl-dev._tcp"
    /// The prompt (and the whole exchange) gives up after this long.
    public static let timeout: TimeInterval = 60

    /// 16 random bytes, base64.
    public static func makeNonce() -> String {
        var rng = SecureRandom()
        return Data((0..<16).map { _ in UInt8.random(in: 0...255, using: &rng) }).base64EncodedString()
    }

    /// The number both screens show: SHA-256 over "mirrorhowl-pair-v1", the device's nonce and the Mac's nonce (the
    /// raw bytes), the first 4 bytes as a big-endian number, modulo 1,000,000, as 6 digits. nil for a bad nonce.
    public static func comparisonNumber(deviceNonce: String, macNonce: String) -> String? {
        guard let d = Data(base64Encoded: deviceNonce), let m = Data(base64Encoded: macNonce), d.count == 16, m.count == 16 else { return nil }
        let digest = SHA256.hash(data: Data("mirrorhowl-pair-v1".utf8) + d + m)
        let value = digest.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return String(format: "%06d", Int(value % 1_000_000))
    }

    /// "482 913", as the screens show it.
    public static func spaced(_ number: String) -> String {
        number.count == 6 ? "\(number.prefix(3)) \(number.suffix(3))" : number
    }

    /// The TXT record of a device's advert: id, name, family, model and protocol version.
    public static func advertTXT(deviceId: String, name: String, family: DeviceFamily, model: String) -> [String: String] {
        ["id": deviceId, "name": name, "family": family.rawValue, "model": model, "pv": String(MirrorProtocol.version)]
    }
}

/// Seen in a device's advert.
public struct AvailableDevice: Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var family: DeviceFamily?
    public var model: String
    public var serviceName: String

    /// nil when the TXT record lacks an id or speaks another protocol version.
    public init?(serviceName: String, txt: [String: String]) {
        guard let id = txt["id"], !id.isEmpty, txt["pv"].flatMap(Int.init) == MirrorProtocol.version else { return nil }
        self.id = id
        self.name = txt["name"] ?? serviceName
        self.family = txt["family"].flatMap(DeviceFamily.init(rawValue:))
        self.model = txt["model"] ?? ""
        self.serviceName = serviceName
    }
}

/// Limits approval requests the Mac shows: one prompt at a time, at most 5 in 5 minutes (like the 5 wrong codes).
public struct ApprovalGate: Sendable, Equatable {
    public var limit = 5
    public var window: TimeInterval = 300
    private var times: [Date] = []

    public init() {}

    /// True when a new request may be shown now (and counts it).
    public mutating func admit(now: Date = Date()) -> Bool {
        times.removeAll { now.timeIntervalSince($0) >= window }
        guard times.count < limit else { return false }
        times.append(now)
        return true
    }
}

/// SecRandomCopyBytes as a RandomNumberGenerator.
private struct SecureRandom: RandomNumberGenerator {
    mutating func next() -> UInt64 {
        var v: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &v) { SecRandomCopyBytes(kSecRandomDefault, 8, $0.baseAddress!) }
        return v
    }
}

extension PairingBook {
    /// Adds a device the user allowed (approval pairing) and returns it with a fresh token.
    public mutating func approve(deviceId: String, name: String, now: Date = Date(), token: String = Pairing.makeToken()) -> PairedDevice {
        let device = PairedDevice(deviceId: deviceId, name: name, token: token, pairedAt: now)
        add(device)
        return device
    }
}
