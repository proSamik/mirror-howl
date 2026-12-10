import Foundation

/// One HTTP/2 frame: RemoteXPC carries its messages in DATA frames over a plain (no TLS) HTTP/2 connection.
public struct HTTP2Frame: Sendable, Equatable {
    public static let data: UInt8 = 0, headers: UInt8 = 1, rstStream: UInt8 = 3, settings: UInt8 = 4
    public static let ping: UInt8 = 6, goAway: UInt8 = 7, windowUpdate: UInt8 = 8
    public static let ack: UInt8 = 0x1, endHeaders: UInt8 = 0x4
    static let headerSize = 9

    public var type: UInt8
    public var flags: UInt8
    public var stream: UInt32
    public var payload: Data

    public init(type: UInt8, flags: UInt8 = 0, stream: UInt32 = 0, payload: Data = Data()) {
        self.type = type; self.flags = flags; self.stream = stream; self.payload = payload
    }

    public func encoded() -> Data {
        var out = Data()
        let n = UInt32(payload.count)
        out.append(contentsOf: [UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF), type, flags])
        out.appendBE(stream & 0x7FFF_FFFF)
        out.append(payload)
        return out
    }

    /// One frame from the start of `data`; nil while it is incomplete. The second value is the bytes it used.
    public static func parse(_ data: Data) -> (HTTP2Frame, Int)? {
        guard data.count >= headerSize else { return nil }
        let b = [UInt8](data.prefix(headerSize))
        let length = Int(b[0]) << 16 | Int(b[1]) << 8 | Int(b[2])
        guard data.count >= headerSize + length else { return nil }
        let stream = (UInt32(b[5]) << 24 | UInt32(b[6]) << 16 | UInt32(b[7]) << 8 | UInt32(b[8])) & 0x7FFF_FFFF
        let start = data.startIndex + headerSize
        return (HTTP2Frame(type: b[3], flags: b[4], stream: stream, payload: Data(data[start..<start + length])), headerSize + length)
    }

    static func settings(_ values: [(UInt16, UInt32)]) -> HTTP2Frame {
        var p = Data()
        for (id, v) in values { p.appendBE(id); p.appendBE(v) }
        return HTTP2Frame(type: settings, payload: p)
    }

    static func windowUpdate(stream: UInt32, increment: UInt32) -> HTTP2Frame {
        var p = Data()
        p.appendBE(increment & 0x7FFF_FFFF)
        return HTTP2Frame(type: windowUpdate, stream: stream, payload: p)
    }
}

/// What the peer did to the connection that ends it.
public struct RemoteXPCClosed: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// The protocol side of one RemoteXPC connection, with no I/O: the opening bytes, request frames, flow control, and
/// incoming bytes turned into XPC messages. The frame order and settings follow pymobiledevice3's remotexpc.py
/// (sniffed from Apple's remoted and devicectl); the device rejects a different opening.
public struct RemoteXPCStream: Sendable {
    public static let rootChannel: UInt32 = 1
    public static let replyChannel: UInt32 = 3
    static let preface = Data("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n".utf8)
    static let maxConcurrentStreams: UInt32 = 100
    static let initialWindow: UInt32 = 16 * 1024 * 1024
    static let windowUpdateThreshold = 1024 * 1024
    static let maxFrame = 16384
    static let settingsInitialWindow: UInt16 = 4

    public struct Received: Sendable {
        /// Non-empty dictionaries, in order.
        public var messages: [XPCValue] = []
        /// Bytes to send back now (settings and ping acknowledgements, window updates).
        public var reply = Data()
        /// The peer's first SETTINGS arrived: the opening handshake is done.
        public var settled = false
        /// The peer granted more send window.
        public var windowOpened = false
        /// Acknowledgements of our own pings, by their 8 opaque bytes.
        public var pingAcks: [Data] = []
    }

    private var nextID: UInt64 = 0
    private var inbound = Data()
    private var partial: [UInt32: Data] = [:]
    private var unacknowledged: [UInt32: Int] = [:]
    private var peerInitialWindow = 65535
    private var connectionWindow = 65535
    private var streamWindows: [UInt32: Int] = [:]
    public private(set) var settled = false

    public init() {}

    /// The client opening, frame for frame as devicectl sends it: the receiving daemon cancels the connection when
    /// HEADERS on the reply channel does not come before the root channel's second message.
    public mutating func openingBytes() -> Data {
        var out = Self.preface
        out += HTTP2Frame.settings([(3, Self.maxConcurrentStreams), (Self.settingsInitialWindow, Self.initialWindow)]).encoded()
        out += HTTP2Frame.windowUpdate(stream: 0, increment: Self.initialWindow - 65535).encoded()
        out += HTTP2Frame(type: HTTP2Frame.headers, flags: HTTP2Frame.endHeaders, stream: Self.rootChannel).encoded()
        out += requestBytes(.dictionary([]))
        out += HTTP2Frame(type: HTTP2Frame.headers, flags: HTTP2Frame.endHeaders, stream: Self.replyChannel).encoded()
        out += dataFrames(XPCMessage(flags: XPCMessage.Flags(rawValue: 0x0201)).encoded(), stream: Self.rootChannel)
        out += dataFrames(XPCMessage(flags: [.alwaysSet, .initHandshake]).encoded(), stream: Self.replyChannel)
        return out
    }

    /// A request on the root channel. Message ids go 0, 1, 3, 5...: the listener aborts when asked to reply to an
    /// even id (only the empty opening message is 0).
    public mutating func requestBytes(_ body: XPCValue, wantingReply: Bool = false) -> Data {
        let bytes = XPCMessage.request(body, id: nextID, wantingReply: wantingReply).encoded()
        nextID = (nextID + 1) | 1
        return dataFrames(bytes, stream: Self.rootChannel)
    }

    /// Whether the peer's flow-control window has room for `bytes` more on the root channel.
    public func canSend(_ bytes: Int) -> Bool {
        min(connectionWindow, streamWindows[Self.rootChannel] ?? peerInitialWindow) >= bytes
    }

    /// The size of the next request's DATA payload, to check against `canSend` before building it.
    public static func requestSize(_ body: XPCValue, wantingReply: Bool = false) -> Int {
        XPCMessage.request(body, id: 0, wantingReply: wantingReply).encoded().count
    }

    public static func pingBytes(_ opaque: Data) -> Data {
        HTTP2Frame(type: HTTP2Frame.ping, payload: opaque.prefix(8)).encoded()
    }

    private mutating func dataFrames(_ bytes: Data, stream: UInt32) -> Data {
        var out = Data()
        var offset = 0
        repeat {
            let chunk = bytes.subdata(in: offset..<min(bytes.count, offset + Self.maxFrame))
            out += HTTP2Frame(type: HTTP2Frame.data, stream: stream, payload: chunk).encoded()
            // Every DATA frame spends the peer's window, the opening ones included.
            connectionWindow -= chunk.count
            streamWindows[stream, default: peerInitialWindow] -= chunk.count
            offset += chunk.count
        } while offset < bytes.count
        return out
    }

    /// Feeds bytes read from the connection. Throws when the peer ends the connection (GOAWAY, a reset stream) or
    /// sends something that is not RemoteXPC.
    public mutating func receive(_ bytes: Data) throws -> Received {
        inbound += bytes
        var r = Received()
        while let (frame, used) = HTTP2Frame.parse(inbound) {
            inbound.removeFirst(used)
            try handle(frame, &r)
        }
        return r
    }

    private mutating func handle(_ f: HTTP2Frame, _ r: inout Received) throws {
        switch f.type {
        case HTTP2Frame.settings where f.flags & HTTP2Frame.ack == 0:
            var p = ByteReaderBE(f.payload)
            while let id = p.u16(), let value = p.u32() {
                if id == Self.settingsInitialWindow {
                    // A new initial window shifts every open stream's window.
                    let delta = Int(value) - peerInitialWindow
                    peerInitialWindow = Int(value)
                    for k in streamWindows.keys { streamWindows[k]! += delta }
                    r.windowOpened = true
                }
            }
            r.reply += HTTP2Frame(type: HTTP2Frame.settings, flags: HTTP2Frame.ack).encoded()
            if !settled { settled = true; r.settled = true }
        case HTTP2Frame.windowUpdate:
            var p = ByteReaderBE(f.payload)
            let inc = Int((p.u32() ?? 0) & 0x7FFF_FFFF)
            if f.stream == 0 { connectionWindow += inc } else { streamWindows[f.stream, default: peerInitialWindow] += inc }
            r.windowOpened = true
        case HTTP2Frame.ping:
            if f.flags & HTTP2Frame.ack != 0 { r.pingAcks.append(f.payload) }
            else { r.reply += HTTP2Frame(type: HTTP2Frame.ping, flags: HTTP2Frame.ack, payload: f.payload).encoded() }
        case HTTP2Frame.goAway:
            throw RemoteXPCClosed("The device closed the connection (GOAWAY).")
        case HTTP2Frame.rstStream:
            throw RemoteXPCClosed("The device reset stream \(f.stream).")
        case HTTP2Frame.data:
            try receiveData(f, &r)
        default:
            break // HEADERS and the rest carry nothing for RemoteXPC
        }
    }

    private mutating func receiveData(_ f: HTTP2Frame, _ r: inout Received) throws {
        guard !f.payload.isEmpty else { return }
        // Replies spend our receive window too: left alone, the device stops sending after 16 MiB.
        let pending = unacknowledged[f.stream, default: 0] + f.payload.count
        if pending >= Self.windowUpdateThreshold {
            unacknowledged[f.stream] = 0
            r.reply += HTTP2Frame.windowUpdate(stream: 0, increment: UInt32(pending)).encoded()
            r.reply += HTTP2Frame.windowUpdate(stream: f.stream, increment: UInt32(pending)).encoded()
        } else {
            unacknowledged[f.stream] = pending
        }
        var buffer = partial[f.stream, default: Data()] + f.payload
        while let (message, used) = try XPCMessage.parse(buffer) {
            buffer = Data(buffer.dropFirst(used))
            // Empty dictionaries and payload-less messages are protocol chatter with nothing to answer.
            if case .dictionary(let entries)? = message.payload, !entries.isEmpty { r.messages.append(message.payload!) }
        }
        partial[f.stream] = buffer
    }
}

/// Big-endian reads for HTTP/2 frame payloads; nil at the end.
struct ByteReaderBE {
    private let bytes: [UInt8]
    private var i = 0
    init(_ data: Data) { bytes = [UInt8](data) }
    mutating func u16() -> UInt16? {
        guard i + 2 <= bytes.count else { return nil }
        defer { i += 2 }
        return UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1])
    }
    mutating func u32() -> UInt32? {
        guard i + 4 <= bytes.count else { return nil }
        defer { i += 4 }
        return bytes[i..<i + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }
}
