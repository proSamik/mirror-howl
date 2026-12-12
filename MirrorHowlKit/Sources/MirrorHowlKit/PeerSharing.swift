import CryptoKit
import Foundation

// Device-to-device file sharing (docs/file-sharing.md).
//
// Through the Mac: the Mac tells each device app which other devices are connected (`peerList`). A device sends a file
// to the Mac with `FileBegin.to` set; the Mac forwards the frames over the target's own connection without saving them
// (`FileRelayTable`), and forwards the target's `fileAck` back.
//
// Directly: the Mac gives each paired device a secret per pair of paired devices (`peerCredentials`). Two devices prove
// to each other that they hold it (`PeerHandshake`), then encrypt every frame with AES-256-GCM (`FrameSealer`).

// MARK: - Messages

/// Another device, as the Mac describes it.
public struct PeerInfo: Codable, Sendable, Equatable, Hashable, Identifiable {
    /// The device's `deviceId`.
    public var id: String
    public var name: String
    public var family: DeviceFamily
    /// Paired, but its app is not connected to the Mac now: the Mac holds what is sent to it until the app connects
    /// (`MirrorProtocol.featureHold`). Only listed for connections that said they understand it. Missing: connected.
    public var away: Bool?

    public init(id: String, name: String, family: DeviceFamily, away: Bool? = nil) {
        self.id = id
        self.name = name
        self.family = family
        self.away = away
    }
}

/// Mac → device: the other devices whose app is connected to the Mac now. Sent after `authResult` and on every change.
public struct PeerList: Codable, Sendable, Equatable {
    public var peers: [PeerInfo]
    public init(peers: [PeerInfo]) { self.peers = peers }
}

/// The secret a device shares with one other paired device, issued by the Mac.
public struct PeerCredential: Codable, Sendable, Equatable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var family: DeviceFamily
    /// Base64 of 32 bytes. The same on both devices of the pair, and on no other device.
    public var secret: String

    public init(id: String, name: String, family: DeviceFamily, secret: String) {
        self.id = id
        self.name = name
        self.family = family
        self.secret = secret
    }

    public var info: PeerInfo { PeerInfo(id: id, name: name, family: family) }
    public var secretData: Data? { Data(base64Encoded: secret).flatMap { $0.count == 32 ? $0 : nil } }
}

/// Mac → device app: every other paired device with its secret. Replaces what the device had (missing = revoked).
public struct PeerCredentials: Codable, Sendable, Equatable {
    public var peers: [PeerCredential]
    public init(peers: [PeerCredential]) { self.peers = peers }

    // Stored by the device apps (App Group on iOS) as JSON.
    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }
    public static func decode(_ data: Data?) -> PeerCredentials {
        guard let data, let c = try? JSONDecoder().decode(PeerCredentials.self, from: data) else { return PeerCredentials(peers: []) }
        return c
    }
}

/// Direct link, first frame from the side that connects (the sender of the files).
public struct PeerHello: Codable, Sendable, Equatable {
    public var protocolVersion: Int
    public var deviceId: String
    public var deviceName: String
    /// Base64 of 16 random bytes.
    public var nonce: String

    public init(protocolVersion: Int = MirrorProtocol.version, deviceId: String, deviceName: String, nonce: String) {
        self.protocolVersion = protocolVersion
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.nonce = nonce
    }
}

/// Direct link, the listener's answer: its id, nonce and proof (`ok`), or why not (and it closes).
public struct PeerHelloReply: Codable, Sendable, Equatable {
    public var ok: Bool
    public var deviceId: String?
    public var deviceName: String?
    public var nonce: String?
    /// Base64 HMAC-SHA256, see `PeerHandshake.replyProof`.
    public var proof: String?
    public var error: String?

    public init(ok: Bool, deviceId: String? = nil, deviceName: String? = nil, nonce: String? = nil, proof: String? = nil, error: String? = nil) {
        self.ok = ok
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.nonce = nonce
        self.proof = proof
        self.error = error
    }
}

/// Direct link, the connecting side's proof.
public struct PeerAuth: Codable, Sendable, Equatable {
    public var proof: String
    public init(proof: String) { self.proof = proof }
}

// MARK: - Credentials (the Mac issues them)

public enum PeerSecrets {
    /// A new random key for the Mac to keep (32 bytes, base64). Every pair secret is derived from it.
    public static func makeMasterKey() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
    }

    /// The secret of the pair `a`, `b`: HKDF-SHA256 over the Mac's master key, salted with both pairing tokens (so
    /// pairing either device again changes it) and bound to both ids. Symmetric: `secret(a, b) == secret(b, a)`.
    public static func secret(master: Data, _ a: PairedDevice, _ b: PairedDevice) -> Data {
        let (lo, hi) = a.deviceId < b.deviceId ? (a, b) : (b, a)
        var salt = Data(SHA256.hash(data: Data(lo.token.utf8)))
        salt.append(Data(SHA256.hash(data: Data(hi.token.utf8))))
        let info = Data("mirrorhowl-peer-v1|\(lo.deviceId)|\(hi.deviceId)".utf8)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: master), salt: salt, info: info, outputByteCount: 32)
        return key.withUnsafeBytes { Data($0) }
    }

    /// What the Mac sends `device`: every other paired device with their pair's secret, sorted by name.
    public static func credentials(for device: PairedDevice, among devices: [PairedDevice], master: Data,
                                   name: (PairedDevice) -> String, family: (PairedDevice) -> DeviceFamily) -> PeerCredentials {
        let peers = devices.filter { $0.deviceId != device.deviceId }.map { other in
            PeerCredential(id: other.deviceId, name: name(other), family: family(other),
                           secret: secret(master: master, device, other).base64EncodedString())
        }
        return PeerCredentials(peers: peers.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }
}

// MARK: - Handshake

public enum PeerHandshake {
    public static let nonceSize = 16
    /// The listener gives up on a connection that has not finished the handshake in this time.
    public static let timeout: TimeInterval = 5

    public static func makeNonce() -> Data {
        var bytes = [UInt8](repeating: 0, count: nonceSize)
        _ = SecRandomCopyBytes(kSecRandomDefault, nonceSize, &bytes)
        return Data(bytes)
    }

    private static func proof(_ label: String, secret: Data, initiator: String, responder: String, initiatorNonce: Data, responderNonce: Data) -> Data {
        var message = Data("\(label)|\(initiator)|\(responder)|".utf8)
        message.append(initiatorNonce)
        message.append(responderNonce)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: secret)))
    }

    /// The listener's proof, in `PeerHelloReply`.
    public static func replyProof(secret: Data, initiator: String, responder: String, initiatorNonce: Data, responderNonce: Data) -> Data {
        proof("mirrorhowl-peer-reply-v1", secret: secret, initiator: initiator, responder: responder, initiatorNonce: initiatorNonce, responderNonce: responderNonce)
    }

    /// The connecting side's proof, in `PeerAuth`.
    public static func authProof(secret: Data, initiator: String, responder: String, initiatorNonce: Data, responderNonce: Data) -> Data {
        proof("mirrorhowl-peer-auth-v1", secret: secret, initiator: initiator, responder: responder, initiatorNonce: initiatorNonce, responderNonce: responderNonce)
    }

    /// Constant-time comparison of a received proof.
    public static func matches(_ received: Data?, _ expected: Data) -> Bool {
        guard let received, received.count == expected.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(received, expected) { diff |= x ^ y }
        return diff == 0
    }

    /// One AES-256-GCM key per direction: HKDF-SHA256 over the pair secret, salted with both nonces.
    public static func sessionKeys(secret: Data, initiator: String, responder: String, initiatorNonce: Data, responderNonce: Data)
        -> (initiatorToResponder: SymmetricKey, responderToInitiator: SymmetricKey) {
        var salt = initiatorNonce
        salt.append(responderNonce)
        func key(_ direction: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt,
                                   info: Data("mirrorhowl-peer-session-v1|\(direction)".utf8), outputByteCount: 32)
        }
        return (key("\(initiator)>\(responder)"), key("\(responder)>\(initiator)"))
    }
}

// MARK: - Encrypted frames

/// Encrypts whole frames for a direct link: the payload of a `sealed` frame is AES-256-GCM of the inner frame's bytes
/// (ciphertext then the 16-byte tag). The 12-byte nonce is 4 zero bytes and a counter (u64 big-endian) that starts at
/// 0 for each direction and goes up by one per frame, so it is never sent and a replayed or reordered frame fails.
public struct FrameSealer: Sendable {
    private let key: SymmetricKey
    public private(set) var counter: UInt64 = 0

    public init(key: SymmetricKey) { self.key = key }

    static func nonce(_ counter: UInt64) -> AES.GCM.Nonce {
        var bytes = Data(count: 4)
        bytes.appendUInt64(counter)
        return try! AES.GCM.Nonce(data: bytes)
    }

    public mutating func seal(_ frame: Frame) throws -> Frame {
        let box = try AES.GCM.seal(frame.encoded(), using: key, nonce: Self.nonce(counter))
        counter += 1
        var payload = box.ciphertext
        payload.append(box.tag)
        return Frame(type: .sealed, channel: .control, payload: payload)
    }
}

public struct FrameOpener: Sendable {
    private let key: SymmetricKey
    public private(set) var counter: UInt64 = 0

    public init(key: SymmetricKey) { self.key = key }

    /// The inner frame of a `sealed` frame. Throws for anything else, a wrong key, a wrong order or a changed byte.
    public mutating func open(_ frame: Frame) throws -> Frame {
        guard frame.type == .sealed, frame.payload.count >= 16 + 6 else { throw ProtocolError.truncatedPayload("sealed frame") }
        let tagStart = frame.payload.endIndex - 16
        let box = try AES.GCM.SealedBox(nonce: FrameSealer.nonce(counter), ciphertext: frame.payload[frame.payload.startIndex..<tagStart],
                                        tag: frame.payload[tagStart...])
        let plain = try AES.GCM.open(box, using: key)
        counter += 1
        var parser = FrameParser()
        let frames = try parser.append(plain)
        guard frames.count == 1, parser.pendingByteCount == 0, frames[0].type != .sealed else { throw ProtocolError.truncatedPayload("sealed frame") }
        return frames[0]
    }
}

// MARK: - Rate limit (the listener)

/// Guards a device's direct listener: at most `maxAttempts` connections a minute from one address, an address that
/// failed the handshake `maxFailures` times is refused for `blockTime`, and at most `maxActive` links at once.
public struct PeerRateLimiter: Sendable {
    public var maxAttempts = 10
    public var maxFailures = 3
    public var blockTime: TimeInterval = 300
    public var maxActive = 4
    private var attempts: [String: [Date]] = [:]
    private var failures: [String: [Date]] = [:]

    public init() {}

    /// Whether to take a new connection from `host` now (and counts it).
    public mutating func allow(host: String, active: Int, now: Date = Date()) -> Bool {
        guard active < maxActive else { return false }
        let recentFailures = (failures[host] ?? []).filter { now.timeIntervalSince($0) < blockTime }
        failures[host] = recentFailures.isEmpty ? nil : recentFailures
        guard recentFailures.count < maxFailures else { return false }
        var recent = (attempts[host] ?? []).filter { now.timeIntervalSince($0) < 60 }
        guard recent.count < maxAttempts else { attempts[host] = recent; return false }
        recent.append(now)
        attempts[host] = recent
        return true
    }

    /// The handshake from `host` failed (unknown device, wrong proof, too slow).
    public mutating func failed(host: String, now: Date = Date()) {
        failures[host, default: []].append(now)
    }
}

// MARK: - Relay (the Mac)

/// The Mac's book of files it is passing from one device to another. Keys are connection ids, so a relay belongs to
/// the exact connections it started on. Not thread safe: guard it with a lock.
public struct FileRelayTable: Sendable {
    public struct Route: Sendable, Equatable {
        public var sender: String
        public var senderTransferId: UInt32
        public var target: String
        public var targetTransferId: UInt32
        public var name: String
    }

    private var bySender: [String: Route] = [:]
    private var byTarget: [String: String] = [:]
    /// Relayed transfers get ids from the top half, so they never clash with the Mac's own sends to that device.
    private var nextId: UInt32 = 0x8000_0000

    public init() {}

    private static func key(_ connection: String, _ id: UInt32) -> String { "\(connection)#\(id)" }

    public var count: Int { bySender.count }

    /// A file from `sender` for `target` starts: the transfer id to use on the target's connection.
    public mutating func open(sender: String, transferId: UInt32, target: String, name: String) -> UInt32 {
        let tid = nextId
        nextId = nextId == UInt32.max ? 0x8000_0000 : nextId + 1
        let route = Route(sender: sender, senderTransferId: transferId, target: target, targetTransferId: tid, name: name)
        if let old = bySender[Self.key(sender, transferId)] { byTarget[Self.key(old.target, old.targetTransferId)] = nil }
        bySender[Self.key(sender, transferId)] = route
        byTarget[Self.key(target, tid)] = Self.key(sender, transferId)
        return tid
    }

    /// The relay a frame from `sender` with this id belongs to, if any.
    public func route(sender: String, transferId: UInt32) -> Route? { bySender[Self.key(sender, transferId)] }

    /// The relay an ack from `target` with this id answers, if any.
    public func route(target: String, transferId: UInt32) -> Route? {
        byTarget[Self.key(target, transferId)].flatMap { bySender[$0] }
    }

    /// Ends one relay (acked, cancelled or failed).
    @discardableResult
    public mutating func close(_ route: Route) -> Route? {
        byTarget[Self.key(route.target, route.targetTransferId)] = nil
        return bySender.removeValue(forKey: Self.key(route.sender, route.senderTransferId))
    }

    /// A connection went away: the relays it sent (cancel them on their targets) and the ones it was receiving (tell
    /// their senders). All of them are ended.
    public mutating func drop(connection: String) -> (sent: [Route], receiving: [Route]) {
        let sent = bySender.values.filter { $0.sender == connection }
        let receiving = bySender.values.filter { $0.target == connection && $0.sender != connection }
        for r in sent + receiving { close(r) }
        return (sent.sorted { $0.senderTransferId < $1.senderTransferId }, receiving.sorted { $0.targetTransferId < $1.targetTransferId })
    }
}

// MARK: - Where to send (the "Send to" picker on a device)

public struct SendTarget: Sendable, Equatable, Identifiable {
    public enum Route: Sendable, Equatable {
        /// To the Mac itself.
        case mac
        /// To this device, through the Mac.
        case relay(String)
        /// To this device over a direct link.
        case direct(String)
        /// Not reachable now; `note` says why.
        case unavailable
    }

    /// "mac" or the device id.
    public var id: String
    public var title: String
    /// nil for the Mac.
    public var family: DeviceFamily?
    public var route: Route
    public var note: String?

    public var isAvailable: Bool { route != .unavailable }

    public init(id: String, title: String, family: DeviceFamily?, route: Route, note: String? = nil) {
        self.id = id
        self.title = title
        self.family = family
        self.route = route
        self.note = note
    }
}

public enum SendTargets {
    public static let macId = "mac"

    /// What the picker lists. With the Mac connected: the Mac, then the devices connected to it (through the Mac), then
    /// the paired devices whose app is away (still through the Mac, which holds the file until the app opens).
    /// Without: the Mac greyed out, then each paired device, "(direct)" when it is found on the network, else greyed
    /// out with what to do.
    public static func list(macName: String, macConnected: Bool, macPeers: [PeerInfo], credentials: [PeerCredential],
                            reachable: Set<String>) -> [SendTarget] {
        func byName(_ a: SendTarget, _ b: SendTarget) -> Bool { a.title.localizedStandardCompare(b.title) == .orderedAscending }
        if macConnected {
            // Devices whose app is away come after the others: the Mac holds what goes to them until the app opens.
            let peers = macPeers.map { p in
                SendTarget(id: p.id, title: p.name, family: p.family, route: .relay(p.id),
                           note: p.away == true ? HoldNotices.openToReceive(p.name) : nil)
            }
            let here = peers.filter { $0.note == nil }.sorted(by: byName), away = peers.filter { $0.note != nil }.sorted(by: byName)
            return [SendTarget(id: macId, title: macName, family: nil, route: .mac)] + here + away
        }
        let mac = SendTarget(id: macId, title: macName, family: nil, route: .unavailable, note: "Not connected")
        let peers = credentials.map { c -> SendTarget in
            if reachable.contains(c.id) { return SendTarget(id: c.id, title: "\(c.name) (direct)", family: c.family, route: .direct(c.id)) }
            let note = c.family.isApple ? HoldNotices.openToReceive(c.name) : "Open Mirror Howl on \(c.name), on the same Wi-Fi"
            return SendTarget(id: c.id, title: c.name, family: c.family, route: .unavailable, note: note)
        }
        return [mac] + peers.filter(\.isAvailable).sorted(by: byName) + peers.filter { !$0.isAvailable }.sorted(by: byName)
    }

    /// The target picked first: the Mac when it is connected, else the first device reachable directly.
    public static func defaultTarget(_ targets: [SendTarget]) -> SendTarget? { targets.first(where: \.isAvailable) }

    /// Whether to ask at all: not when the Mac is the only place a file can go (today's flow, no extra step).
    public static func needsChoice(_ targets: [SendTarget]) -> Bool {
        let available = targets.filter(\.isAvailable)
        return !(available.count == 1 && available[0].route == .mac) && !available.isEmpty
    }
}

/// One "Send to" sheet. It starts on the default (the Mac when it is connected) every time, never on an earlier
/// sheet's choice; list updates (the Mac connecting, devices coming and going) never move a row the person picked; and
/// it sends only when Send is tapped, to the row that was shown checked, once.
public struct SendChoice: Sendable, Equatable {
    public private(set) var targets: [SendTarget] = []
    public private(set) var selectedId = SendTargets.macId
    /// The person picked a row in this sheet.
    public private(set) var picked = false
    /// Send was tapped and taken: nothing more goes out of this sheet.
    public private(set) var confirmed = false

    public init(targets: [SendTarget] = []) {
        update(targets)
    }

    /// The row shown checked, when it can be sent to.
    public var selected: SendTarget? { targets.first { $0.id == selectedId && $0.isAvailable } }

    /// New targets. The picked row stays while it can be reached; when it goes, or nothing was picked, the default.
    public mutating func update(_ new: [SendTarget]) {
        targets = new
        if picked, selected != nil { return }
        picked = false
        selectedId = SendTargets.defaultTarget(new)?.id ?? SendTargets.macId
    }

    /// The person tapped a row. False (and nothing changes) when it can't be reached or Send was already taken.
    @discardableResult
    public mutating func pick(_ id: String) -> Bool {
        guard !confirmed, targets.contains(where: { $0.id == id && $0.isAvailable }) else { return false }
        selectedId = id
        picked = true
        return true
    }

    /// Send tapped while `shownId` was the checked row: that target, once. nil when the checked row changed since it
    /// was drawn, it can't be reached now, or Send was already taken.
    public mutating func confirm(shownId: String) -> SendTarget? {
        guard !confirmed, shownId == selectedId, let target = selected else { return nil }
        confirmed = true
        return target
    }
}
