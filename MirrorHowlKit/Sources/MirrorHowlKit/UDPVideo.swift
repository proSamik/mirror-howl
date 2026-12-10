import CryptoKit
import Foundation

// Video over UDP, the real-time path (like Apple's screen sharing): frames are cut into datagrams of at most 1200
// bytes, nothing is retransmitted. A frame with a missing piece is dropped, and so is everything after it until the
// next keyframe, which the Mac asks for over the TCP control connection. Every datagram is signed (HMAC-SHA256, cut to
// 16 bytes) with a key both sides derive from the pairing token, so nothing else can inject video.
//
// Datagram: u8 magic 0xD7, u8 version 1, u8 channel, u8 flags (bit 0 keyframe, bit 1 probe), u32 session id,
// u32 frame number, u16 fragment index, u16 fragment count, u64 capture time (µs, device clock), payload, 16-byte tag.
// The reassembled payload is one encoded `Frame` (videoConfig or videoFrame), as on TCP.

/// Mac → device over TCP: where to send UDP video and how to sign it.
public struct UDPOffer: Codable, Sendable, Equatable {
    public var port: UInt16
    /// Base64, 32 random bytes per connection.
    public var salt: String
    public var sessionId: UInt32

    public init(port: UInt16, salt: String, sessionId: UInt32) {
        self.port = port
        self.salt = salt
        self.sessionId = sessionId
    }
}

/// Mac → device over TCP, every second: what arrived over UDP in that second.
public struct VideoFeedback: Codable, Sendable, Equatable {
    public var channel: UInt8
    /// Missing datagrams, percent.
    public var lossPercent: Double
    /// Datagrams that arrived and were signed correctly.
    public var received: Int

    public init(channel: UInt8, lossPercent: Double, received: Int) {
        self.channel = channel
        self.lossPercent = lossPercent
        self.received = received
    }
}

public enum UDPVideo {
    public static let maxDatagram = 1200
    public static let headerSize = 24
    public static let tagSize = 16
    public static var maxPayload: Int { maxDatagram - headerSize - tagSize }

    /// The signing key for one connection: HKDF-SHA256 over the pairing token, with the Mac's random salt, bound to
    /// the device and its role (app or broadcast).
    public static func key(token: String, salt: Data, deviceId: String, role: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(token.utf8)), salt: salt,
                               info: Data("devmirror-udp-v1|\(deviceId)|\(role)".utf8), outputByteCount: 32)
    }

    static func tag(_ bytes: Data, key: SymmetricKey) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: bytes, using: key).prefix(tagSize))
    }
}

public struct UDPPacket: Sendable, Equatable {
    public var channel: UInt8
    public var keyframe: Bool
    public var probe: Bool
    public var sessionId: UInt32
    public var frameNumber: UInt32
    public var index: UInt16
    public var count: UInt16
    public var captureMicros: UInt64
    public var payload: Data

    public init(channel: UInt8, keyframe: Bool, probe: Bool = false, sessionId: UInt32, frameNumber: UInt32, index: UInt16, count: UInt16,
                captureMicros: UInt64, payload: Data) {
        self.channel = channel
        self.keyframe = keyframe
        self.probe = probe
        self.sessionId = sessionId
        self.frameNumber = frameNumber
        self.index = index
        self.count = count
        self.captureMicros = captureMicros
        self.payload = payload
    }

    /// Header, payload and tag.
    public func sealed(key: SymmetricKey) -> Data {
        var out = Data(capacity: UDPVideo.headerSize + payload.count + UDPVideo.tagSize)
        out.append(0xD7)
        out.append(1)
        out.append(channel)
        out.append((keyframe ? 1 : 0) | (probe ? 2 : 0))
        out.appendUInt32(sessionId)
        out.appendUInt32(frameNumber)
        out.appendUInt16(index)
        out.appendUInt16(count)
        out.appendUInt64(captureMicros)
        out.append(payload)
        out.append(UDPVideo.tag(out, key: key))
        return out
    }

    /// The session id, read before the key is known (to find the key). Nil if it is not one of ours.
    public static func sessionId(of datagram: Data) -> UInt32? {
        guard datagram.count >= UDPVideo.headerSize + UDPVideo.tagSize, datagram[datagram.startIndex] == 0xD7,
              datagram[datagram.startIndex + 1] == 1 else { return nil }
        return datagram.readUInt32(at: datagram.startIndex + 4)
    }

    /// Checks the tag (constant time) and parses. Nil for anything not signed with `key`.
    public static func open(_ datagram: Data, key: SymmetricKey) -> UDPPacket? {
        let d = Data(datagram)
        guard d.count >= UDPVideo.headerSize + UDPVideo.tagSize, d[0] == 0xD7, d[1] == 1 else { return nil }
        let body = d.prefix(d.count - UDPVideo.tagSize)
        let tag = d.suffix(UDPVideo.tagSize)
        let expected = HMAC<SHA256>.authenticationCode(for: body, using: key)
        guard Data(expected.prefix(UDPVideo.tagSize)).withUnsafeBytes({ e in tag.withUnsafeBytes { t in timingSafeEqual(e, t) } }) else { return nil }
        var r = ByteReader(body)
        guard r.uint8() != nil, r.uint8() != nil, let channel = r.uint8(), let flags = r.uint8(), let session = r.uint32(),
              let number = r.uint32(), let index = r.uint16(), let count = r.uint16(), let capture = r.uint64(),
              count > 0, index < count else { return nil }
        return UDPPacket(channel: channel, keyframe: flags & 1 != 0, probe: flags & 2 != 0, sessionId: session, frameNumber: number,
                         index: index, count: count, captureMicros: capture, payload: r.rest())
    }

    private static func timingSafeEqual(_ a: UnsafeRawBufferPointer, _ b: UnsafeRawBufferPointer) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}

/// Device side: one per channel. Cuts encoded frames into signed datagrams.
public struct UDPPacketizer: Sendable {
    public let sessionId: UInt32
    public let channel: UInt8
    private let key: SymmetricKey
    public private(set) var nextFrame: UInt32 = 1

    public init(sessionId: UInt32, channel: UInt8, key: SymmetricKey) {
        self.sessionId = sessionId
        self.channel = channel
        self.key = key
    }

    /// `bytes`: one encoded `Frame`.
    public mutating func packetize(_ bytes: Data, keyframe: Bool, captureMicros: UInt64) -> [Data] {
        let size = UDPVideo.maxPayload
        let count = max(1, (bytes.count + size - 1) / size)
        guard count <= Int(UInt16.max) else { return [] }
        let number = nextFrame
        nextFrame &+= 1
        var out: [Data] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let start = bytes.startIndex + i * size
            let piece = bytes[start..<min(start + size, bytes.endIndex)]
            out.append(UDPPacket(channel: channel, keyframe: keyframe, sessionId: sessionId, frameNumber: number, index: UInt16(i),
                                 count: UInt16(count), captureMicros: captureMicros, payload: Data(piece)).sealed(key: key))
        }
        return out
    }

    /// A tiny signed datagram that tells the Mac UDP gets through (before any video).
    public func probe() -> Data {
        UDPPacket(channel: channel, keyframe: false, probe: true, sessionId: sessionId, frameNumber: 0, index: 0, count: 1,
                  captureMicros: MonoClock.nowMicros(), payload: Data()).sealed(key: key)
    }
}

/// Mac side: one per channel. Puts frames back together; never waits for a resend.
///
/// A frame is lost when a piece is still missing `deadlineMicros` after its first piece, when a newer frame starts, or
/// when no piece of it arrived at all (a gap in frame numbers). After a loss, frames are dropped until a keyframe, and
/// the caller asks the device for one.
public struct UDPReassembler: Sendable {
    public enum Event: Sendable, Equatable {
        /// One encoded `Frame`, complete.
        case frame(Data, keyframe: Bool)
        /// Frames were lost: ask for a keyframe.
        case lost
    }

    private struct Pending: Sendable {
        var pieces: [Data?]
        var received = 0
        var keyframe: Bool
        var firstAt: UInt64
    }

    public var deadlineMicros: UInt64 = 30_000
    private var pending: [UInt32: Pending] = [:]
    private var lastClosed: UInt32?
    public private(set) var waitingForKeyframe = false
    /// Datagrams expected and received for frames closed since the last `takeStats()`.
    private var expected = 0
    private var received = 0

    public init() {}

    public mutating func add(_ p: UDPPacket, now: UInt64) -> [Event] {
        guard !p.probe else { return [] }
        if let lastClosed, p.frameNumber <= lastClosed { return [] } // late or repeated
        var events: [Event] = []
        var lostAny = false
        var newestDropped: UInt32?
        // A newer frame started: older unfinished frames are lost.
        for (n, f) in pending where n < p.frameNumber {
            expected += f.pieces.count
            received += f.received
            pending[n] = nil
            lostAny = true
            newestDropped = max(newestDropped ?? n, n)
        }
        // Frames of which nothing arrived at all.
        let base = [lastClosed, newestDropped].compactMap { $0 }.max()
        let from = (base ?? (p.frameNumber &- 1)) &+ 1
        if p.frameNumber > from, pending[p.frameNumber] == nil {
            let missing = Int(p.frameNumber - from)
            expected += missing
            lostAny = true
        }
        if lostAny {
            lastClosed = p.frameNumber &- 1
            waitingForKeyframe = true
            events.append(.lost)
        }

        var f = pending[p.frameNumber] ?? Pending(pieces: Array(repeating: nil, count: Int(p.count)), keyframe: p.keyframe, firstAt: now)
        guard Int(p.index) < f.pieces.count else { return events }
        if f.pieces[Int(p.index)] == nil {
            f.pieces[Int(p.index)] = p.payload
            f.received += 1
        }
        guard f.received == f.pieces.count else { pending[p.frameNumber] = f; return events }

        pending[p.frameNumber] = nil
        lastClosed = p.frameNumber
        expected += f.pieces.count
        received += f.received
        if waitingForKeyframe && !f.keyframe { return events }
        if f.keyframe { waitingForKeyframe = false }
        var bytes = Data(capacity: f.pieces.reduce(0) { $0 + ($1?.count ?? 0) })
        for piece in f.pieces { if let piece { bytes.append(piece) } }
        events.append(.frame(bytes, keyframe: f.keyframe))
        return events
    }

    /// Frames still missing pieces after the deadline are lost.
    public mutating func tick(now: UInt64) -> [Event] {
        let late = pending.filter { now > $0.value.firstAt + deadlineMicros }
        guard !late.isEmpty else { return [] }
        for (n, f) in late {
            expected += f.pieces.count
            received += f.received
            pending[n] = nil
            lastClosed = max(lastClosed ?? n, n)
        }
        waitingForKeyframe = true
        return [.lost]
    }

    /// Loss since the last call, percent (0 when nothing was expected), and datagrams received.
    public mutating func takeStats() -> (lossPercent: Double, received: Int) {
        defer { expected = 0; received = 0 }
        guard expected > 0 else { return (0, received) }
        return (Double(max(0, expected - received)) / Double(expected) * 100, received)
    }
}
