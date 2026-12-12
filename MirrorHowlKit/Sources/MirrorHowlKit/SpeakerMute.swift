import Foundation

/// Keeps an iPhone or iPad silent while the Mac plays its sound, like iPhone Mirroring: the Mac brings the device's
/// volume to 0 with hardware volume presses (fast touch) and puts the level back when it stops playing. The sound the
/// Mac gets does not change with the device's volume (ReplayKit's app audio is taken before it). Pure logic: the Mac
/// asks `next` what to press, with the level the device app reported (it can only read it while it is in front, so
/// a report comes when the Mac opens the app to start sharing, and when the person opens it).
///
/// - The level to put back is saved when the device goes silent, and kept (the Mac stores this value) until it is
///   put back, so a crash or a lost connection is repaired at the next connect.
/// - The presses are counted: 16 steps from any level reach 0, and the same number of steps up from 0 puts it back.
/// - A report above 0 while the device is held silent means the person turned it up: that is their choice, it is
///   not pressed down again, and their level is left as it is afterwards.
/// - Hardware presses move in steps of 1/16: a level set with the slider between two steps comes back to the step
///   nearest to it.
public struct SpeakerMute: Codable, Sendable, Equatable {
    public static let steps = 16

    /// The level to put back, 0...1, while the device is held silent.
    public private(set) var saved: Double?
    /// The device was pressed to 0.
    public private(set) var silentConfirmed = false
    /// The person turned the device up while it was held silent.
    public private(set) var personTookOver = false

    public enum Action: Equatable, Sendable {
        case none
        case down(Int)
        case up(Int)
    }

    public init() {}

    /// The device is held silent now, or will be put back.
    public var isActive: Bool { saved != nil }

    static func presses(_ level: Double) -> Int { Int((max(0, min(1, level)) * Double(steps)).rounded()) }

    /// What to press now. `silent`: the device should be silent (the Mac plays its sound). `volume`: a level the
    /// device reported since the last presses, nil when there is none.
    public mutating func next(silent: Bool, volume: Double?) -> Action {
        if silent {
            if personTookOver { return .none }
            guard let volume else { return .none }
            if saved == nil {
                saved = volume
                silentConfirmed = true
                return volume <= 0.001 ? .none : .down(Self.presses(volume) + 1) // one more: between two steps still reaches 0
            }
            if volume > 0.001 { personTookOver = true } // it was pressed to 0 and is up again: the person did that
            return .none
        }
        guard let level = saved else { return .none }
        defer { self = SpeakerMute() }
        if personTookOver { return .none }
        // From the level now when it is known, else from 0 (where it was left).
        let now = volume ?? 0
        let diff = Self.presses(level) - Self.presses(now)
        return diff > 0 ? .up(diff) : diff < 0 ? .down(-diff) : .none
    }
}
