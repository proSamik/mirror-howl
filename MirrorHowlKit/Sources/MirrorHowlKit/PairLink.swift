import Foundation

/// The Mac's pairing QR code and link (docs/protocol.md, "Pairing link"):
/// `mirrorhowl://pair?v=1&name=<Mac name>&id=<Mac id>&code=<one-time code>&hosts=<IP,IP>&port=<port>`.
/// Scanning it (Camera app or the app's own scanner) pairs with that Mac using the typed-code request, so the code keeps
/// its one use, 5-minute expiry and 5-try limit.
public struct PairLink: Sendable, Equatable {
    public static let scheme = "mirrorhowl"
    public static let version = 1

    public var name: String
    /// The Mac's id: the `id` in its `_devmirror._tcp` TXT record, to find it by Bonjour when no host answers.
    public var id: String
    public var code: String
    public var hosts: [String]
    public var port: UInt16?

    public init(name: String, id: String, code: String, hosts: [String], port: UInt16?) {
        self.name = name
        self.id = id
        self.code = code
        self.hosts = hosts
        self.port = port
    }

    /// nil for another scheme or path, a newer version, or a missing name or 6-digit code.
    public init?(url: URL) {
        guard url.scheme?.lowercased() == Self.scheme, url.host?.lowercased() == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ key: String) -> String? { items.first { $0.name == key }?.value }
        guard value("v").flatMap(Int.init) == Self.version, let name = value("name"), !name.isEmpty,
              let code = value("code").map(Pairing.normalize(code:)), code.count == 6 else { return nil }
        self.init(name: name, id: value("id") ?? "", code: code,
                  hosts: (value("hosts") ?? "").split(separator: ",").map(String.init).filter { !$0.isEmpty },
                  port: value("port").flatMap(UInt16.init))
    }

    /// The link the QR code holds (query values percent-encoded by URLComponents).
    public var url: URL {
        var c = URLComponents()
        c.scheme = Self.scheme
        c.host = "pair"
        c.queryItems = [URLQueryItem(name: "v", value: String(Self.version)), URLQueryItem(name: "name", value: name),
                        URLQueryItem(name: "id", value: id), URLQueryItem(name: "code", value: code),
                        URLQueryItem(name: "hosts", value: hosts.joined(separator: ",")),
                        URLQueryItem(name: "port", value: port.map(String.init) ?? "")]
        // "+" is a space to some decoders: encode it too.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url!
    }
}

extension NetworkAddresses {
    /// This machine's IPv4 addresses on active interfaces, loopback excluded (for the pairing link).
    public static func localIPv4() -> [String] {
        var out: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(p.pointee.ifa_flags)
            guard let addr = p.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let s = String(decoding: host.prefix { $0 != 0 }.map(UInt8.init), as: UTF8.self)
                if !out.contains(s) { out.append(s) }
            }
        }
        return out
    }
}
