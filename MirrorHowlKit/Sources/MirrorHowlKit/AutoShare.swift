import Foundation

/// When the Mac may start a device's screen sharing by itself ("Start sharing when a device first connects").
///
/// Once per Mac app session per device: the first time it connects. After that, sharing starts only when someone asks
/// (Start Sharing on the device or the Mac, or an agent's start_screen_share). A stop by the person (on the device or
/// the Mac) is remembered across reconnects, device app relaunches and Mac app restarts, until they start sharing
/// again. A broadcast that was live when the connection dropped reconnects by itself; that is not a new start.
public struct AutoShareRule: Equatable, Sendable {
    /// The person stopped sharing on this device and hasn't started it since. Kept between Mac app runs.
    public var userStopped: Bool
    /// This Mac app session already started sharing on this device, tried to, or saw it shared.
    public var usedThisSession = false

    public init(userStopped: Bool = false) {
        self.userStopped = userStopped
    }

    /// Whether the Mac may start sharing by itself now.
    public func mayAutoStart(settingOn: Bool) -> Bool {
        settingOn && !userStopped && !usedThisSession
    }

    /// The Mac is starting sharing by itself (counts even if it fails: it is not tried again this session).
    public mutating func autoStarting() {
        usedThisSession = true
    }

    /// Someone asked to start sharing (device app, Mac, or an agent).
    public mutating func startRequested() {
        userStopped = false
        usedThisSession = true
    }

    /// A broadcast connected (new, or one that kept running across a reconnect). Only a person's request or the one
    /// automatic start can begin one, so a stop is no longer in force.
    public mutating func sharingConnected() {
        userStopped = false
        usedThisSession = true
    }

    /// Stopped from the Mac (its Stop Sharing button or stop_screen_share).
    public mutating func stoppedFromMac() {
        userStopped = true
    }

    /// The broadcast ended. With a goodbye from the device, the person stopped it there (the app's Stop Sharing or
    /// Control Center), unless the device was locked or the broadcast paused: a lock ends sharing without being a
    /// choice. Without a goodbye it crashed or the network dropped: nothing to remember.
    public mutating func sharingEnded(saidGoodbye: Bool, paused: Bool, locked: Bool) {
        if saidGoodbye, !paused, !locked { userStopped = true }
    }
}
