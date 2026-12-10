import Foundation
import Network

public enum NetworkAddresses {
    /// The host part of an endpoint as a string usable in a URL host ("192.168.1.4", "fe80::1%en0").
    public static func hostString(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let a): return "\(a)"
        case .ipv6(let a): return "\(a)"
        case .name(let n, _): return n
        @unknown default: return nil
        }
    }
}
