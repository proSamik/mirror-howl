import Foundation

/// The messages fast touch sends to iOS 27's CoreDevice services, and the bits of the Mac's state it reads to find
/// them. Learned from pymobiledevice3 (GPL-3.0): remote/remote_service_discovery.py, remote/native_tunnel.py and
/// remote/core_device/hid_service.py. Pure data, so the tests compare it byte for byte with what pymobiledevice3 sends.
public enum CoreDeviceProtocol {
    public static let indigoService = "com.apple.coredevice.hid.indigo"
    /// Only used for a ping: Indigo events never answer, this service's list of HID surfaces does.
    public static let universalHIDService = "com.apple.coredevice.hid.universalhidservice"

    // MARK: Remote Service Discovery (RSD)

    /// The RSD handshake. `uuid` must be the one the host's remoted uses on this tunnel: iOS 27.2 closes every service
    /// it advertised when a peer comes back with a different one.
    public static func rsdHandshake(uuid: UUID) -> XPCValue {
        .dictionary([
            ("MessageType", .string("Handshake")),
            ("MessagingProtocolVersion", .uint64(7)),
            ("UUID", .uuid(uuid)),
            ("Properties", .dictionary([
                ("RemoteXPCVersionFlags", .uint64(0x0100_0000_0000_0006)),
                ("SensitivePropertiesVisible", .bool(true)),
            ])),
            ("Services", .dictionary([])),
        ])
    }

    /// Service name to TCP port, from the device's answer to the handshake (its "peer info").
    public static func servicePorts(peerInfo: XPCValue) -> [String: Int] {
        var ports: [String: Int] = [:]
        for (name, entry) in peerInfo["Services"]?.dictionaryEntries ?? [] {
            guard let port = entry["Port"] else { continue }
            if let p = port.intValue ?? port.stringValue.flatMap({ Int($0) }) { ports[name] = p }
        }
        return ports
    }

    /// The device's hardware UDID from the handshake's peer info (Properties.UniqueDeviceID); nil when not sent. Fast
    /// touch checks it against the UDID it asked remotepairingd for, so input can only go to that device.
    public static func peerUDID(peerInfo: XPCValue) -> String? {
        peerInfo["Properties"]?["UniqueDeviceID"]?.stringValue
    }

    // MARK: Indigo HID (com.apple.coredevice.hid.indigo)

    public enum TouchPhase: UInt64, Sendable { case start = 0, position = 1, end = 2 }
    public enum ButtonState: UInt64, Sendable { case down = 1, up = 2 }

    /// One finger event. x and y are 0...1 in the panel's native portrait orientation; `edge` marks a system edge
    /// swipe (NativeTouch.Edge); target 0 is the main screen.
    public static func digitizer(x: Double, y: Double, phase: TouchPhase, edge: Int = 0) -> XPCValue {
        func unit(_ v: Double) -> Double { min(max(v, 0), 1) }
        return .dictionary([
            ("messageType", .string("IndigoDigitizerEvent")),
            ("payload", .dictionary([
                ("pointOne", .dictionary([("x", .double(unit(x))), ("y", .double(unit(y)))])),
                ("eventType", .uint64(phase.rawValue)),
                ("edge", .uint64(UInt64(max(edge, 0)))),
                ("target", .uint64(0)),
            ])),
            ("featureIdentifier", .string("com.apple.coredevice.feature.remote.hid.digitizer")),
        ])
    }

    /// One hardware button state change (HID usage page and code, e.g. 0x0C/0x40 for Home).
    public static func button(page: Int, code: Int, state: ButtonState) -> XPCValue {
        .dictionary([
            ("messageType", .string("IndigoButtonEvent")),
            ("payload", .dictionary([
                ("state", .uint64(state.rawValue)),
                ("usagePage", .uint64(UInt64(page))),
                ("usageCode", .uint64(UInt64(code))),
            ])),
            ("featureIdentifier", .string("com.apple.coredevice.feature.remote.hid.button")),
        ])
    }

    /// The universal HID service's list of surfaces: a cheap request with an answer, to prove the tunnel is alive.
    public static let connectedServicesRequest: XPCValue = .dictionary([
        ("featureIdentifier", .string("com.apple.coredevice.feature.remote.universalhidservice")),
        ("messageType", .string("Request")),
        ("payload", .dictionary([("connectedServices", .dictionary([]))])),
    ])

    // MARK: Finding the tunnel's RSD port

    /// A TCP connection in the kernel's socket table.
    public struct SocketEntry: Sendable, Equatable {
        public var pid: Int32
        public var isIPv6: Bool
        /// 16 bytes, the IPv6 address (an IPv4 one sits in the last 4).
        public var foreignAddress: Data
        public var foreignPort: UInt16
        public init(pid: Int32, isIPv6: Bool, foreignAddress: Data, foreignPort: UInt16) {
            self.pid = pid; self.isIPv6 = isIPv6; self.foreignAddress = foreignAddress; self.foreignPort = foreignPort
        }
    }

    static let xsoSocket: UInt32 = 0x001, xsoInpcb: UInt32 = 0x010
    static let inpIPv6: UInt8 = 0x02

    /// Parses `sysctl -b net.inet.tcp.pcblist_n`: a header, then per connection a socket record (with the owning pid)
    /// and an inpcb record (addresses and ports), each `{u32 length, u32 kind}`, 8-byte aligned, ended by a 24-byte
    /// trailer.
    public static func socketTable(_ data: Data) -> [SocketEntry] {
        let b = [UInt8](data)
        func u32(_ o: Int) -> UInt32 { UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24 }
        guard b.count >= 4 else { return [] }
        var out: [SocketEntry] = []
        var offset = Int(u32(0))
        var pid: Int32?
        var inpcb: (Bool, Data, UInt16)?
        while offset + 8 <= b.count {
            let length = Int(u32(offset)), kind = u32(offset + 4)
            if length == 24 || length < 8 || offset + length > b.count { break }
            if kind == xsoSocket, offset + 72 <= b.count {
                pid = Int32(bitPattern: u32(offset + 68))
            } else if kind == xsoInpcb, offset + 64 <= b.count {
                let port = UInt16(b[offset + 16]) << 8 | UInt16(b[offset + 17])
                inpcb = (b[offset + 44] & inpIPv6 != 0, Data(b[(offset + 48)..<(offset + 64)]), port)
            }
            if let p = pid, let (v6, addr, port) = inpcb {
                out.append(SocketEntry(pid: p, isIPv6: v6, foreignAddress: addr, foreignPort: port))
                pid = nil; inpcb = nil
            }
            offset += (length + 7) / 8 * 8
        }
        return out
    }

    /// Established TCP connections from `nettop -n -x -L 1 -m tcp -J interface,state` CSV: process rows
    /// ("remoted.342,,,") own the socket rows after them ("tcp6 fd9c::2.50000<->fd9c::1.57646,utun4,Established,").
    /// IPv6 scope suffixes ("%utun4") are dropped.
    public static func nettopConnections(csv: String) -> [(pid: Int32, address: String, port: Int)] {
        var out: [(pid: Int32, address: String, port: Int)] = []
        var pid: Int32?
        for line in csv.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            let first = fields.first ?? ""
            guard first.hasPrefix("tcp4 ") || first.hasPrefix("tcp6 "), let arrow = first.range(of: "<->") else {
                // A process row: "<name>.<pid>".
                pid = first.split(separator: ".").last.flatMap { Int32($0) }
                continue
            }
            guard let p = pid, fields.count >= 3, fields[2] == "Established" else { continue }
            let foreign = String(first[arrow.upperBound...])
            // "addr.port" for IPv6, "addr:port" for IPv4.
            let sep: Character = foreign.filter { $0 == ":" }.count == 1 ? ":" : "."
            guard let cut = foreign.lastIndex(of: sep), let port = Int(foreign[foreign.index(after: cut)...]) else { continue }
            let address = foreign[..<cut].split(separator: "%").first.map(String.init) ?? ""
            out.append((p, address, port))
        }
        return out
    }

    /// The host remoted's own UUID from `remotectl dumpstate` ("Local device", then "UUID: ...").
    public static func remotedUUID(dumpstate: String) -> UUID? {
        let lines = dumpstate.components(separatedBy: "\n")
        guard let i = lines.firstIndex(of: "Local device"), i + 1 < lines.count else { return nil }
        let line = lines[i + 1].trimmingCharacters(in: .whitespaces)
        guard line.hasPrefix("UUID: ") else { return nil }
        return UUID(uuidString: String(line.dropFirst(6)))
    }
}
