import Foundation

/// iPhone and iPad system navigation for mouse users, like iPhone Mirroring's buttons: every edge gesture is computed from the
/// current screen size (WebDriverAgent window size, in points), so portrait and landscape both work.
public enum SystemAction: String, Sendable, CaseIterable, Codable {
    case home
    case appSwitcher = "app_switcher"
    case controlCenter = "control_center"
    case notificationCenter = "notification_center"
    case spotlight
    case lock

    public var title: String {
        switch self {
        case .home: return "Home Screen"
        case .appSwitcher: return "App Switcher"
        case .controlCenter: return "Control Center"
        case .notificationCenter: return "Notification Center"
        case .spotlight: return "Spotlight"
        case .lock: return "Lock"
        }
    }
}

/// One step of a W3C touch action.
public enum TouchStep: Sendable, Equatable {
    case move(x: Double, y: Double, ms: Int)
    case down
    case up
    case pause(ms: Int)
}

/// Timings for the quick system gestures sent as real HID touches (fast touch). WebDriverAgent needs the slow shapes;
/// real touches do not. Tunable without a rebuild (Mac: `defaults write <bundle id> DMSwitcherStop 0.6` etc.).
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
    /// Quick App Switcher for real HID touches: one swipe up from the bottom edge, a short still hold, lift.
    public static func fastAppSwitcher(_ s: CGSizeValue, tuning t: FastGestureTuning = .standard) -> [TouchStep] {
        [.move(x: s.width / 2, y: s.height - 1, ms: 0), .down,
         .move(x: s.width / 2, y: s.height * t.switcherStop, ms: t.switcherMoveMs),
         .pause(ms: t.switcherHoldMs), .up]
    }

    /// Replaces the duration of the moving step(s) of a slow shape (edge swipes are one move after `down`).
    static func quick(_ steps: [TouchStep], ms: Int) -> [TouchStep] {
        steps.map { if case .move(let x, let y, let d) = $0, d > 0 { return .move(x: x, y: y, ms: ms) }; return $0 }
    }

    /// Slow two-step swipe up from the bottom edge, then a 1 s hold. Verified on an iPad in landscape;
    /// a faster single move goes to the Home Screen instead.
    /// iPhone: the same two-step move scaled to the phone, to about 55% of the height.
    public static func appSwitcher(_ s: CGSizeValue, family: DeviceFamily = .ipad, stopAt: Double? = nil, holdMs: Int = 1000) -> [TouchStep] {
        switch family {
        case .ipad:
            return [.move(x: s.width / 2, y: s.height - 1, ms: 0), .down,
                    .move(x: s.width / 2, y: s.height - 90, ms: 250),
                    .move(x: s.width / 2, y: s.height * (stopAt ?? 0.64), ms: 700),
                    .pause(ms: holdMs), .up]
        case .iphone:
            return [.move(x: s.width / 2, y: s.height - 1, ms: 0), .down,
                    .move(x: s.width / 2, y: s.height - min(60, s.height * 0.07), ms: 200),
                    .move(x: s.width / 2, y: s.height * (stopAt ?? 0.55), ms: 600),
                    .pause(ms: holdMs), .up]
        }
    }

    /// The retry when the first try did not open the switcher (seen from the Home Screen): longer hold, higher stop.
    public static func appSwitcherRetry(_ s: CGSizeValue, family: DeviceFamily = .ipad) -> [TouchStep] {
        appSwitcher(s, family: family, stopAt: family == .ipad ? 0.6 : 0.5, holdMs: 1300)
    }

    /// True when the Home Screen's app icons are visible (so the App Switcher is not open).
    public static func homeScreenVisible(_ elements: [UITreeTrimmer.Element]) -> Bool {
        elements.filter { $0.type == "Icon" }.count >= 3
    }

    /// Whether the App Switcher is open: SpringBoard is in front and its Home Screen icons are not visible.
    /// If the tree cannot be read, returns nil (unknown).
    public static func appSwitcherIsOpen(bridge: any AgentBridge) async -> Bool? {
        guard let active = try? await bridge.activeAppBundleId(), let elements = try? await UIActions.elements(bridge) else { return nil }
        return active == ScreenShareAutomation.springboard && !homeScreenVisible(elements)
    }

    /// Swipe down from the top edge near the right corner. Verified on the device.
    /// iPhone: from the top-right corner, right of the Dynamic Island.
    public static func controlCenter(_ s: CGSizeValue, family: DeviceFamily = .ipad) -> [TouchStep] {
        switch family {
        case .ipad:
            let x = s.width - 58
            return [.move(x: x, y: 2, ms: 0), .down, .move(x: x, y: min(450, s.height - 1), ms: 300), .up]
        case .iphone:
            let x = s.width - max(24, s.width * 0.08)
            return [.move(x: x, y: 2, ms: 0), .down, .move(x: x, y: s.height * 0.5, ms: 300), .up]
        }
    }

    /// Swipe down from the top edge left of the centre. Best effort (not verified on a device).
    /// iPhone: from the top left of the island, down to 60% of the height.
    public static func notificationCenter(_ s: CGSizeValue, family: DeviceFamily = .ipad) -> [TouchStep] {
        let x = s.width * (family == .iphone ? 0.25 : 0.3)
        let end = family == .iphone ? s.height * 0.6 : min(450, s.height - 1)
        return [.move(x: x, y: 2, ms: 0), .down, .move(x: x, y: end, ms: 300), .up]
    }

    /// Short swipe down in the middle of the Home Screen. Verified on the device (opens "Search or Ask").
    public static func spotlight(_ s: CGSizeValue, family: DeviceFamily = .ipad) -> [TouchStep] {
        [.move(x: s.width / 2, y: s.height * 0.35, ms: 0), .down, .move(x: s.width / 2, y: s.height * 0.6, ms: 250), .up]
    }

    /// The body for `POST /session/:id/actions`.
    public static func actionsBody(_ steps: [TouchStep]) -> JSONValue {
        let items: [JSONValue] = steps.map {
            switch $0 {
            case .move(let x, let y, let ms): return ["type": "pointerMove", "duration": .int(ms), "x": .double(x), "y": .double(y)]
            case .down: return ["type": "pointerDown", "button": 0]
            case .up: return ["type": "pointerUp", "button": 0]
            case .pause(let ms): return ["type": "pause", "duration": .int(ms)]
            }
        }
        return ["actions": [["type": "pointer", "id": "finger1", "parameters": ["pointerType": "touch"], "actions": .array(items)]]]
    }

    /// Runs a system action. Returns a short description.
    /// `verify`: check that the App Switcher opened by reading the screen's tree, and retry once. That read is slow on
    /// SpringBoard (seconds), so it is off by default: send the gesture and let the stream show the result.
    /// With fast touch (real HID touches) the gestures use the quick shapes in `tuning`; WebDriverAgent keeps the slow,
    /// verified shapes.
    public static func perform(_ action: SystemAction, bridge: any AgentBridge, family: DeviceFamily = .ipad,
                                      verify: Bool = false, verifyDelay: Duration = .milliseconds(900),
                                      tuning: FastGestureTuning = .standard) async throws -> String {
        let fast = await bridge.hasFastTouch()
        switch action {
        case .home:
            try await bridge.press(.home)
        case .lock:
            try await bridge.lock()
        case .appSwitcher:
            let size = try await bridge.windowSize()
            try await bridge.performTouch(fast ? fastAppSwitcher(size, tuning: tuning) : appSwitcher(size, family: family))
            guard verify else { return "App Switcher gesture sent." }
            try? await Task.sleep(for: verifyDelay)
            if await appSwitcherIsOpen(bridge: bridge) == false {
                // Seen from the Home Screen: the first swipe sometimes does nothing. Try once more, slower and higher.
                try await bridge.performTouch(appSwitcherRetry(size, family: family))
                try? await Task.sleep(for: verifyDelay)
                if await appSwitcherIsOpen(bridge: bridge) == false {
                    return "The App Switcher did not open after two tries. Take a screenshot to see the screen."
                }
                return "App Switcher opened (second try)."
            }
            return "App Switcher opened."
        case .controlCenter:
            let steps = controlCenter(try await bridge.windowSize(), family: family)
            try await bridge.performTouch(fast ? quick(steps, ms: tuning.edgeSwipeMs) : steps)
        case .notificationCenter:
            let steps = notificationCenter(try await bridge.windowSize(), family: family)
            try await bridge.performTouch(fast ? quick(steps, ms: tuning.edgeSwipeMs) : steps)
        case .spotlight:
            // The swipe opens Spotlight from the Home Screen, so go there first.
            try await bridge.press(.home)
            try? await Task.sleep(for: .milliseconds(fast ? tuning.homeSettleMs : 800))
            let steps = spotlight(try await bridge.windowSize(), family: family)
            try await bridge.performTouch(fast ? quick(steps, ms: tuning.edgeSwipeMs) : steps)
        }
        return "\(action.title) done."
    }
}

/// Keyboard shortcut modifiers, with XCUIKeyModifierFlags values.
public enum KeyModifier: String, Sendable, CaseIterable {
    case shift, control, option, command

    public var flag: Int {
        switch self {
        case .shift: return 1 << 1
        case .control: return 1 << 2
        case .option: return 1 << 3
        case .command: return 1 << 4
        }
    }

    public static func flags(_ modifiers: [KeyModifier]) -> Int { modifiers.reduce(0) { $0 | $1.flag } }
}
