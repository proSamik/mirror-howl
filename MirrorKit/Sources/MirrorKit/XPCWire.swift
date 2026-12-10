import Foundation

/// One XPC object as RemoteXPC puts it on the wire (CoreDevice services on iOS 17 and later). The layout and constants
/// come from pymobiledevice3 (GPL-3.0, remote/xpc_message.py); the tests check our bytes against what it produces.
public indirect enum XPCValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int64(Int64)
    case uint64(UInt64)
    case double(Double)
    /// Nanoseconds since 1970.
    case date(Int64)
    case data(Data)
    case string(String)
    case uuid(UUID)
    case array([XPCValue])
    /// Keys in wire order: the device sees them in the order we send them.
    case dictionary([(String, XPCValue)])
    /// A type we do not decode (file descriptors, endpoints, file transfers, ...): only its type tag is kept.
    case unsupported(UInt32)

    public static func == (a: XPCValue, b: XPCValue) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case let (.bool(x), .bool(y)): return x == y
        case let (.int64(x), .int64(y)): return x == y
        case let (.uint64(x), .uint64(y)): return x == y
        case let (.double(x), .double(y)): return x == y
        case let (.date(x), .date(y)): return x == y
        case let (.data(x), .data(y)): return x == y
        case let (.string(x), .string(y)): return x == y
        case let (.uuid(x), .uuid(y)): return x == y
        case let (.array(x), .array(y)): return x == y
        case let (.dictionary(x), .dictionary(y)): return x.count == y.count && zip(x, y).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        case let (.unsupported(x), .unsupported(y)): return x == y
        default: return false
        }
    }

    public subscript(key: String) -> XPCValue? {
        if case .dictionary(let entries) = self { return entries.first { $0.0 == key }?.1 }
        return nil
    }

    public var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    public var arrayValue: [XPCValue]? { if case .array(let a) = self { return a }; return nil }
    public var dictionaryEntries: [(String, XPCValue)]? { if case .dictionary(let d) = self { return d }; return nil }
    /// Ports and counts arrive as uint64 or int64 depending on the sender.
    public var intValue: Int? {
        switch self {
        case .uint64(let v): return Int(exactly: v)
        case .int64(let v): return Int(exactly: v)
        default: return nil
        }
    }
}

public struct XPCDecodeError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// The XPC object encoding: a 32-bit type tag, then a little-endian body; strings, data and dictionary keys are
/// padded to 4 bytes, measured from where each value starts.
public enum XPCWire {
    enum Tag: UInt32 {
        case null = 0x1000, bool = 0x2000, int64 = 0x3000, uint64 = 0x4000, double = 0x5000, date = 0x7000
        case data = 0x8000, string = 0x9000, uuid = 0xA000, fd = 0xB000, shmem = 0xC000, array = 0xE000, dictionary = 0xF000
        case fileTransfer = 0x1A000
    }

    public static func encode(_ value: XPCValue) -> Data {
        var out = Data()
        write(value, into: &out)
        return out
    }

    static func write(_ value: XPCValue, into out: inout Data) {
        switch value {
        case .null: out.appendLE(Tag.null.rawValue)
        case .bool(let b): out.appendLE(Tag.bool.rawValue); out.appendLE(UInt32(b ? 1 : 0))
        case .int64(let v): out.appendLE(Tag.int64.rawValue); out.appendLE(v)
        case .uint64(let v): out.appendLE(Tag.uint64.rawValue); out.appendLE(v)
        case .double(let v): out.appendLE(Tag.double.rawValue); out.appendLE(v.bitPattern)
        case .date(let v): out.appendLE(Tag.date.rawValue); out.appendLE(v)
        case .data(let d):
            out.appendLE(Tag.data.rawValue); out.appendLE(UInt32(d.count)); out.append(d); out.pad4(d.count)
        case .string(let s):
            let bytes = Data(s.utf8) + [0]
            out.appendLE(Tag.string.rawValue); out.appendLE(UInt32(bytes.count)); out.append(bytes); out.pad4(bytes.count)
        case .uuid(let u):
            out.appendLE(Tag.uuid.rawValue); withUnsafeBytes(of: u.uuid) { out.append(contentsOf: $0) }
        case .array(let items):
            var body = Data()
            body.appendLE(UInt32(items.count))
            for item in items { write(item, into: &body) }
            out.appendLE(Tag.array.rawValue); out.appendLE(UInt32(body.count)); out.append(body)
        case .dictionary(let entries):
            var body = Data()
            body.appendLE(UInt32(entries.count))
            for (key, item) in entries {
                let k = Data(key.utf8) + [0]
                body.append(k); body.pad4(k.count)
                write(item, into: &body)
            }
            out.appendLE(Tag.dictionary.rawValue); out.appendLE(UInt32(body.count)); out.append(body)
        case .unsupported(let tag): out.appendLE(tag)
        }
    }

    public static func decode(_ data: Data) throws -> XPCValue {
        var r = XPCReader(data)
        return try read(&r, depth: 0)
    }

    static func read(_ r: inout XPCReader, depth: Int) throws -> XPCValue {
        guard depth < 64 else { throw XPCDecodeError("XPC object nested too deeply") }
        let raw = try r.u32()
        guard let tag = Tag(rawValue: raw) else { return .unsupported(raw) }
        switch tag {
        case .null: return .null
        case .bool: return .bool(try r.u32() != 0)
        case .int64: return .int64(Int64(bitPattern: try r.u64()))
        case .uint64: return .uint64(try r.u64())
        case .double: return .double(Double(bitPattern: try r.u64()))
        case .date: return .date(Int64(bitPattern: try r.u64()))
        case .data:
            let n = Int(try r.u32())
            let d = try r.bytes(n); try r.skip(padding(n))
            return .data(d)
        case .string:
            let n = Int(try r.u32())
            var d = try r.bytes(n); try r.skip(padding(n))
            if d.last == 0 { d.removeLast() }
            return .string(String(decoding: d, as: UTF8.self))
        case .uuid:
            let d = try r.bytes(16)
            return .uuid(d.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) })
        case .fd: _ = try r.u32(); return .unsupported(raw)
        case .shmem: _ = try r.u64(); return .unsupported(raw)
        case .fileTransfer:
            _ = try r.u64() // transfer id
            _ = try read(&r, depth: depth + 1)
            return .unsupported(raw)
        case .array, .dictionary:
            let length = Int(try r.u32())
            var body = XPCReader(try r.bytes(length))
            let count = Int(try body.u32())
            if tag == .array {
                var items: [XPCValue] = []
                for _ in 0..<count { items.append(try read(&body, depth: depth + 1)) }
                return .array(items)
            }
            var entries: [(String, XPCValue)] = []
            for _ in 0..<count {
                let start = body.offset
                let key = try body.cString()
                try body.skip(padding(body.offset - start))
                entries.append((key, try read(&body, depth: depth + 1)))
            }
            return .dictionary(entries)
        }
    }

    static func padding(_ n: Int) -> Int { (4 - n % 4) % 4 }
}

/// A RemoteXPC message: a 24-byte header (magic, flags, body size, message id), then an optional payload header and
/// one XPC object.
public struct XPCMessage: Sendable, Equatable {
    public struct Flags: OptionSet, Sendable, Equatable {
        public let rawValue: UInt32
        public init(rawValue: UInt32) { self.rawValue = rawValue }
        public static let alwaysSet = Flags(rawValue: 0x0000_0001)
        public static let dataPresent = Flags(rawValue: 0x0000_0100)
        public static let wantingReply = Flags(rawValue: 0x0001_0000)
        public static let reply = Flags(rawValue: 0x0002_0000)
        public static let initHandshake = Flags(rawValue: 0x0040_0000)
    }

    static let magic: UInt32 = 0x29B0_0B92
    static let payloadMagic: UInt32 = 0x4213_3742
    static let payloadVersion: UInt32 = 5
    static let headerSize = 24

    public var flags: Flags
    public var id: UInt64
    public var payload: XPCValue?

    public init(flags: Flags = .alwaysSet, id: UInt64 = 0, payload: XPCValue? = nil) {
        self.flags = flags; self.id = id; self.payload = payload
    }

    /// A request, flagged the way pymobiledevice3's create_xpc_wrapper flags it.
    public static func request(_ body: XPCValue, id: UInt64, wantingReply: Bool = false) -> XPCMessage {
        var flags: Flags = .alwaysSet
        if case .dictionary(let entries) = body, !entries.isEmpty { flags.insert(.dataPresent) }
        if wantingReply { flags.insert(.wantingReply) }
        return XPCMessage(flags: flags, id: id, payload: body)
    }

    public func encoded() -> Data {
        var body = Data()
        if let payload {
            body.appendLE(Self.payloadMagic); body.appendLE(Self.payloadVersion)
            XPCWire.write(payload, into: &body)
        }
        var out = Data()
        out.appendLE(Self.magic); out.appendLE(flags.rawValue); out.appendLE(UInt64(body.count)); out.appendLE(id)
        out.append(body)
        return out
    }

    /// Parses one message from the start of `data`. Nil when `data` holds only part of it; the second value is how
    /// many bytes it used. A payload that does not parse becomes nil, as in pymobiledevice3.
    public static func parse(_ data: Data) throws -> (XPCMessage, Int)? {
        guard data.count >= headerSize else { return nil }
        var r = XPCReader(data)
        guard try r.u32() == magic else { throw XPCDecodeError("not a RemoteXPC message (bad magic)") }
        let flags = Flags(rawValue: try r.u32())
        let size = try r.u64()
        let id = try r.u64()
        guard size <= UInt64(Int32.max) else { throw XPCDecodeError("RemoteXPC message too large") }
        let total = headerSize + Int(size)
        guard data.count >= total else { return nil }
        var body = XPCReader(try r.bytes(Int(size)))
        var payload: XPCValue?
        if (try? body.u32()) == payloadMagic, (try? body.u32()) == payloadVersion {
            payload = try? XPCWire.read(&body, depth: 0)
        }
        return (XPCMessage(flags: flags, id: id, payload: payload), total)
    }
}

/// Little-endian reads that throw at the end of the data instead of trapping.
struct XPCReader {
    private let data: Data
    private(set) var offset: Int

    init(_ data: Data) { self.data = Data(data); offset = 0 }

    var remaining: Int { data.count - offset }

    mutating func bytes(_ n: Int) throws -> Data {
        guard n >= 0, n <= remaining else { throw XPCDecodeError("truncated XPC data") }
        defer { offset += n }
        return data.subdata(in: offset..<offset + n)
    }

    mutating func skip(_ n: Int) throws { _ = try bytes(n) }
    mutating func u8() throws -> UInt8 { try bytes(1)[0] }
    mutating func u32() throws -> UInt32 { try bytes(4).withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) } }
    mutating func u64() throws -> UInt64 { try bytes(8).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) } }

    mutating func cString() throws -> String {
        guard let end = data[offset...].firstIndex(of: 0) else { throw XPCDecodeError("unterminated XPC string") }
        let s = String(decoding: data[offset..<end], as: UTF8.self)
        offset = end + 1
        return s
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func appendBE<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
    mutating func pad4(_ n: Int) { append(contentsOf: [UInt8](repeating: 0, count: XPCWire.padding(n))) }
}
