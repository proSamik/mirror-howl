import Foundation

/// Which CoreDevice device (hardware UDID) belongs to a Mirror Howl device. The device app cannot read its own UDID,
/// so the Mac matches `xcrun devicectl list devices` by model, and by exact name when several have that model. It
/// never guesses: when the match is not unique the answer is nil, and fast touch stays off ("not ready") instead of
/// driving another device. The tunnel then checks the UDID the device itself reports (CoreDeviceProtocol.peerUDID).
public enum CoreDeviceMatch {
    public struct Candidate: Sendable, Equatable {
        public var udid: String, model: String, name: String
        public init(udid: String, model: String, name: String) { self.udid = udid; self.model = model; self.name = name }
    }

    public enum Outcome: Sendable, Equatable {
        case found(String)
        /// devicectl lists no device of this model.
        case missing
        /// Several devices of this model and the name does not single one out.
        case ambiguous(count: Int)
    }

    public static func match(model: String, name: String, in candidates: [Candidate]) -> Outcome {
        guard !model.isEmpty else { return .missing }
        let same = candidates.filter { $0.model == model && !$0.udid.isEmpty }
        if same.count == 1 { return .found(same[0].udid) }
        if same.isEmpty { return .missing }
        let named = same.filter { !name.isEmpty && $0.name == name }
        return named.count == 1 ? .found(named[0].udid) : .ambiguous(count: same.count)
    }

    public static func udid(model: String, name: String, in candidates: [Candidate]) -> String? {
        if case .found(let u) = match(model: model, name: name, in: candidates) { return u }
        return nil
    }
}

/// When the Mac may tap the remembered Start spot of the system sharing sheet without reading the screen first.
/// The tap is blind, so it needs the device app's own word that the sheet is up: a report made during this start
/// (at most `lead` before it), fresh (at most `maxAge` old at the moment of the tap), while the app is in front.
/// Anything else (a late report, a tunnel that was reconnecting, the app gone to the background) and the spot is not
/// tapped: the flow falls back to reading the screen and taps only a Start button it actually sees.
public enum QuickSheetGuard {
    public static let maxAge: Double = 1.0
    public static let lead: Double = 1.0

    public static func mayTap(reportedAt: Date?, attemptStart: Date, now: Date, appInFront: Bool) -> Bool {
        guard let reportedAt, appInFront else { return false }
        guard reportedAt >= attemptStart.addingTimeInterval(-lead), reportedAt <= now.addingTimeInterval(0.05) else { return false }
        return now.timeIntervalSince(reportedAt) <= maxAge
    }
}
