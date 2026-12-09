import Foundation
import Network

/// A monotonic clock in microseconds (same idea on the device and the Mac; different origins).
public enum MonoClock {
    public static func nowMicros() -> UInt64 { clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000 }
}

/// Estimates (device clock − Mac clock) from ping/pong round trips. The sample with the smallest round trip is the
/// most accurate (min RTT / 2 method), among the last `window` samples.
public struct ClockSync: Sendable, Equatable {
    public struct Sample: Sendable, Equatable {
        public var rtt: Int64
        public var offset: Int64
    }

    public private(set) var samples: [Sample] = []
    public var window = 20

    public init() {}

    /// `macSent` and `macReceived` on the Mac's clock, `device` the device clock when it answered (µs).
    public mutating func add(macSent: UInt64, macReceived: UInt64, device: UInt64) {
        guard macReceived >= macSent else { return }
        let rtt = Int64(macReceived - macSent)
        let offset = Int64(device) - Int64(macSent) - rtt / 2
        samples.append(Sample(rtt: rtt, offset: offset))
        if samples.count > window { samples.removeFirst(samples.count - window) }
    }

    /// device − Mac, in µs; nil before the first sample.
    public var offset: Int64? { samples.min { $0.rtt < $1.rtt }?.offset }
    public var bestRTT: Int64? { samples.map(\.rtt).min() }

    /// Glass-to-glass latency in ms for a frame captured at `deviceCapture` (device clock) and shown at `macShown`.
    public func latencyMilliseconds(deviceCapture: UInt64, macShown: UInt64) -> Double? {
        guard let offset else { return nil }
        let captureOnMac = Int64(deviceCapture) - offset
        return Double(Int64(macShown) - captureOnMac) / 1000
    }
}

/// Percentiles over the last N values.
public struct RollingStats: Sendable, Equatable {
    public private(set) var values: [Double] = []
    public var capacity: Int

    public init(capacity: Int = 240) { self.capacity = capacity }

    public mutating func add(_ v: Double) {
        values.append(v)
        if values.count > capacity { values.removeFirst(values.count - capacity) }
    }

    /// p in 0...100, nearest rank.
    public func percentile(_ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let rank = Int((p / 100 * Double(sorted.count)).rounded(.up)) - 1
        return sorted[min(max(rank, 0), sorted.count - 1)]
    }
}

/// Ping and pong payloads: ping carries the sender's clock; pong echoes it and adds the answerer's clock.
public enum PingPayload {
    public static func ping(now: UInt64 = MonoClock.nowMicros()) -> Data {
        var d = Data(); d.appendUInt64(now); return d
    }

    public static func pong(echo ping: Data, now: UInt64 = MonoClock.nowMicros()) -> Data {
        var d = Data(ping.prefix(8)); d.appendUInt64(now); return d
    }

    /// (sent by the Mac, device clock) from a pong. The device clock is missing in pongs from older apps.
    public static func parsePong(_ d: Data) -> (sent: UInt64, device: UInt64?)? {
        var r = ByteReader(d)
        guard let sent = r.uint64() else { return nil }
        return (sent, r.uint64())
    }
}

/// Which network path a connection uses: peer-to-peer Wi-Fi (AWDL, like Continuity) or the Wi-Fi network.
public enum PathKind {
    /// awdl0 / llw0 are the peer-to-peer interfaces.
    public static func isPeerToPeer(interface name: String) -> Bool { name.hasPrefix("awdl") || name.hasPrefix("llw") }

    /// The interface a ready connection uses (the first one its path lists).
    public static func interfaceName(_ path: NWPath?) -> String? { path?.availableInterfaces.first?.name }

    public static func isDirect(_ path: NWPath?) -> Bool { interfaceName(path).map(isPeerToPeer(interface:)) ?? false }

    /// For logs: "peer-to-peer (awdl0)" or "Wi-Fi (en0)".
    public static func describe(_ path: NWPath?) -> String {
        guard let path, let first = path.availableInterfaces.first else { return "unknown" }
        if isPeerToPeer(interface: first.name) { return "peer-to-peer (\(first.name))" }
        return "\(first.type == .wifi ? "Wi-Fi" : first.type == .wiredEthernet ? "Ethernet" : "network") (\(first.name))"
    }

    /// Short label from an interface name: awdl0/llw0 are peer-to-peer.
    public static func label(interface: String) -> String { isPeerToPeer(interface: interface) ? "peer-to-peer" : "Wi-Fi" }

    /// For people (overlay, Settings): from a `describe` string.
    public static func friendly(_ description: String) -> String {
        if description.hasPrefix("peer-to-peer") { return "Direct (peer-to-peer)" }
        if description == "unknown" || description == "not connected" { return description == "unknown" ? "Unknown" : "Not connected" }
        return "Wi-Fi router"
    }
}
