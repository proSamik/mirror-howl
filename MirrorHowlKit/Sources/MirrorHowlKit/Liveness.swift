import Foundation

/// Tells when a connection to the Mac is dead. The Mac pings every 2 s, so a trusted connection that hears nothing for
/// `limit` is gone (the Mac quit or restarted without its goodbye reaching the device, or the peer-to-peer link went
/// away); TCP alone takes minutes to notice. A quick check (`startCheck`, after the Mac's Bonjour service came back)
/// gives it `checkWindow` to answer a ping. Time the device spent suspended does not count: no timer runs then.
public struct Liveness: Sendable {
    public var limit: TimeInterval = 7
    public var checkWindow: TimeInterval = 2.5
    /// A gap between ticks longer than this means the app was suspended.
    public var suspendGap: TimeInterval = 3
    public private(set) var lastHeard: Date
    public private(set) var checkDeadline: Date?
    private var lastTick: Date

    public init(now: Date = Date()) {
        lastHeard = now
        lastTick = now
    }

    /// Bytes arrived from the Mac.
    public mutating func heard(at now: Date = Date()) {
        lastHeard = now
        checkDeadline = nil
    }

    /// Starts a quick check. False when one is already running (no second ping needed).
    public mutating func startCheck(at now: Date = Date()) -> Bool {
        guard checkDeadline == nil else { return false }
        checkDeadline = now + checkWindow
        return true
    }

    /// Called about every second. True when the connection is dead.
    public mutating func tick(at now: Date = Date()) -> Bool {
        if now.timeIntervalSince(lastTick) > suspendGap {
            lastHeard = now
            if checkDeadline != nil { checkDeadline = now + checkWindow }
        }
        lastTick = now
        if now.timeIntervalSince(lastHeard) > limit { return true }
        if let checkDeadline, now >= checkDeadline { return true }
        return false
    }

    /// Seconds since the Mac was last heard.
    public func silence(at now: Date = Date()) -> Int { Int(now.timeIntervalSince(lastHeard)) }
}
