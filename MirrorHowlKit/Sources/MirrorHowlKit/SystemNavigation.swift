import Foundation

/// iPhone and iPad system navigation for mouse users, like iPhone Mirroring's buttons: every edge gesture is computed from the
/// current screen size in points, so portrait and landscape both work.
public enum SystemAction: String, Sendable, CaseIterable, Codable {
    case home
    case appSwitcher = "app_switcher"
    case controlCenter = "control_center"
    case notificationCenter = "notification_center"
    case spotlight
    case lock
    /// Back: Android's back action; on iPhone and iPad the swipe from the left edge.
    case back

    public var title: String {
        switch self {
        case .home: return "Home Screen"
        case .appSwitcher: return "App Switcher"
        case .controlCenter: return "Control Center"
        case .notificationCenter: return "Notification Center"
        case .spotlight: return "Spotlight"
        case .lock: return "Lock"
        case .back: return "Back"
        }
    }
}

/// One step of a one-finger gesture.
public enum TouchStep: Sendable, Equatable {
    case move(x: Double, y: Double, ms: Int)
    case down
    case up
    case pause(ms: Int)
}

/// Timings for the system gestures, sent as real HID touches (fast touch). Tunable without a rebuild
/// (Mac: `defaults write <bundle id> DMSwitcherStop 0.6` etc.).
public struct FastGestureTuning: Sendable, Equatable {
    /// App Switcher: swipe up from the bottom edge to this fraction of the height...
    public var switcherStop: Double = 0.6
    /// ...over this long...
    public var switcherMoveMs: Int = 250
    /// ...then hold still this long before lifting (the pause is what makes it the switcher, not Home).
    public var switcherHoldMs: Int = 350
    /// Control Center, Notification Center and Spotlight swipes.
    public var edgeSwipeMs: Int = 200
    /// Spotlight goes Home first; wait this long for the Home Screen.
    public var homeSettleMs: Int = 400

    public init() {}
    public init(switcherStop: Double?, switcherMoveMs: Int?, switcherHoldMs: Int?, edgeSwipeMs: Int?, homeSettleMs: Int?) {
        if let v = switcherStop, v > 0.2, v < 0.95 { self.switcherStop = v }
        if let v = switcherMoveMs, v >= 50, v <= 2000 { self.switcherMoveMs = v }
        if let v = switcherHoldMs, v >= 0, v <= 3000 { self.switcherHoldMs = v }
        if let v = edgeSwipeMs, v >= 50, v <= 2000 { self.edgeSwipeMs = v }
        if let v = homeSettleMs, v >= 0, v <= 3000 { self.homeSettleMs = v }
    }
    public static let standard = FastGestureTuning()
}

public enum SystemGestures {
    /// App Switcher: one swipe up from the bottom edge, a short still hold, lift.
    public static func appSwitcher(_ s: CGSizeValue, tuning t: FastGestureTuning = .standard) -> [TouchStep] {
        [.move(x: s.width / 2, y: s.height - 1, ms: 0), .down,
         .move(x: s.width / 2, y: s.height * t.switcherStop, ms: t.switcherMoveMs),
         .pause(ms: t.switcherHoldMs), .up]
    }

    /// Swipe down from the top edge near the right corner. Verified on the device.
    /// iPhone: from the top-right corner, right of the Dynamic Island.
    public static func controlCenter(_ s: CGSizeValue, family: DeviceFamily = .ipad, ms: Int = FastGestureTuning.standard.edgeSwipeMs) -> [TouchStep] {
        switch family {
        case .ipad:
            let x = s.width - 58
            return [.move(x: x, y: 2, ms: 0), .down, .move(x: x, y: min(450, s.height - 1), ms: ms), .up]
        case .iphone, .android:
            let x = s.width - max(24, s.width * 0.08)
            return [.move(x: x, y: 2, ms: 0), .down, .move(x: x, y: s.height * 0.5, ms: ms), .up]
        }
    }

    /// Swipe down from the top edge left of the centre. Best effort.
    /// iPhone: from the top left of the island, down to 60% of the height.
    public static func notificationCenter(_ s: CGSizeValue, family: DeviceFamily = .ipad, ms: Int = FastGestureTuning.standard.edgeSwipeMs) -> [TouchStep] {
        let x = s.width * (family == .iphone ? 0.25 : 0.3)
        let end = family == .iphone ? s.height * 0.6 : min(450, s.height - 1)
        return [.move(x: x, y: 2, ms: 0), .down, .move(x: x, y: end, ms: ms), .up]
    }

    /// Short swipe down in the middle of the Home Screen. Verified on the device (opens "Search or Ask").
    public static func spotlight(_ s: CGSizeValue, ms: Int = FastGestureTuning.standard.edgeSwipeMs) -> [TouchStep] {
        [.move(x: s.width / 2, y: s.height * 0.35, ms: 0), .down, .move(x: s.width / 2, y: s.height * 0.6, ms: ms), .up]
    }

    /// Swipe right from the left edge, mid height: iOS's back gesture in apps that use it.
    public static func back(_ s: CGSizeValue) -> [TouchStep] {
        [.move(x: 1, y: s.height / 2, ms: 0), .down, .move(x: s.width * 0.6, y: s.height / 2, ms: 220), .up]
    }

    /// Swipe right along the bottom edge: iOS's gesture for the app used before the one in front.
    public static func previousApp(_ s: CGSizeValue) -> [TouchStep] {
        [.move(x: s.width * 0.25, y: s.height - 1, ms: 0), .down, .move(x: s.width * 0.75, y: s.height - 1, ms: 200), .up]
    }

    /// Runs a system action. Returns a short description.
    public static func perform(_ action: SystemAction, control: DeviceControl, family: DeviceFamily = .ipad,
                               tuning: FastGestureTuning = .standard) async throws -> String {
        // Android's accessibility service has these as actions of its own.
        if let name = AndroidGlobalAction.name(for: action), try await control.globalAction(name) { return "\(action.title) done." }
        if family == .android, action == .spotlight { throw HubError("Spotlight is not on Android.") }
        switch action {
        case .home:
            try await control.press(.home)
        case .lock:
            try await control.lock()
        case .appSwitcher:
            try await control.performTouch(appSwitcher(await control.screenSize(), tuning: tuning))
            return "App Switcher gesture sent."
        case .controlCenter:
            try await control.performTouch(controlCenter(await control.screenSize(), family: family, ms: tuning.edgeSwipeMs))
        case .notificationCenter:
            try await control.performTouch(notificationCenter(await control.screenSize(), family: family, ms: tuning.edgeSwipeMs))
        case .spotlight:
            // The swipe opens Spotlight from the Home Screen, so go there first.
            try await control.press(.home)
            try? await Task.sleep(for: .milliseconds(tuning.homeSettleMs))
            try await control.performTouch(spotlight(await control.screenSize(), ms: tuning.edgeSwipeMs))
        case .back:
            try await control.performTouch(back(await control.screenSize()))
        }
        return "\(action.title) done."
    }
}
