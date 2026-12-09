import Foundation

/// Reads and acts on the iPad screen through the Agent Bridge, with system UI frames fixed for landscape.
public enum UIActions {
    /// The frontmost app's tree with portrait-point subtrees converted. Never fails because of orientation lookups.
    public static func normalizedTree(_ bridge: any AgentBridge) async throws -> (tree: JSONValue, converted: Int) {
        let source = try await bridge.source()
        let orientation = (try? await bridge.orientation()) ?? nil
        guard let size = try? await bridge.windowSize() else { return (source, 0) }
        return SystemUIFix.normalize(source, orientation: orientation, screen: size)
    }

    public static func elements(_ bridge: any AgentBridge) async throws -> [UITreeTrimmer.Element] {
        UITreeTrimmer.elements(from: try await normalizedTree(bridge).tree)
    }

    /// Taps the first visible element whose text matches one of `texts`. Returns the element, or nil if none.
    @discardableResult
    public static func tapVisible(_ texts: [String], type: String? = nil, bridge: any AgentBridge,
                                  elements: [UITreeTrimmer.Element]? = nil) async throws -> UITreeTrimmer.Element? {
        let all: [UITreeTrimmer.Element]
        if let elements { all = elements } else { all = try await Self.elements(bridge) }
        for text in texts {
            if let e = UITreeTrimmer.find(text, type: type, in: all).first {
                try await bridge.tap(x: e.centerX, y: e.centerY)
                return e
            }
        }
        return nil
    }

    /// `tap_element`: system UI that was reported in portrait points is tapped at its fixed centre; everything else
    /// with WebDriverAgent's find element + click, which needs no coordinates. Falls back to the tree.
    public static func tapElement(label: String, type: String?, index: Int, bridge: any AgentBridge) async throws -> String {
        let all = (try? await elements(bridge)) ?? []
        let inTree = UITreeTrimmer.find(label, type: type, in: all)
        if index < inTree.count, inTree[index].convertedFromPortrait {
            let e = inTree[index]
            try await bridge.tap(x: e.centerX, y: e.centerY)
            return "Tapped \(e.type) \"\(e.text)\" at (\(Int(e.centerX)), \(Int(e.centerY)))."
        }
        let ids = (try? await bridge.findElements(using: "predicate string", value: WDAClient.predicate(text: label, type: type))) ?? []
        if index < ids.count {
            try await bridge.click(elementId: ids[index])
            return "Tapped element \(index + 1) of \(ids.count) matching \"\(label)\"."
        }
        if index < inTree.count {
            let e = inTree[index]
            try await bridge.tap(x: e.centerX, y: e.centerY)
            return "Tapped \(e.type) \"\(e.text)\" at (\(Int(e.centerX)), \(Int(e.centerY)))."
        }
        let found = max(ids.count, inTree.count)
        if found > 0 { throw HubError("Only \(found) elements match \"\(label)\"; index \(index) is out of range.") }
        throw HubError("No element matches \"\(label)\"\(type.map { " of type \($0)" } ?? ""). Call get_ui_tree to see what is on screen.")
    }
}

/// Starts the iPad's screen broadcast with no touch on the iPad: open the iPad app, tap its broadcast button,
/// tap "Start Sharing" in the system sheet, wait for frames, then go back to the app that was in front.
public struct ScreenShareAutomation: Sendable {
    /// accessibilityIdentifier of the broadcast picker's button in the iPad app.
    public static let pickerIdentifier = "broadcastPicker"
    /// What WebDriverAgent shows for the picker button when the identifier is missing.
    public static let pickerFallbackLabels = ["broadcastPicker", "ModuleIcon"]
    /// The system sheet's button: "Start Sharing" on iPadOS 27, "Start Broadcast" before.
    public static let startLabels = ["Start Sharing", "Start Broadcast"]
    public static let springboard = "com.apple.springboard"
    /// The system Screen Sharing panel's stop button, visible while the panel stays open after starting.
    public static let stopLabels = ["Stop Sharing", "Stop Broadcast"]

    public let bridge: any AgentBridge
    public let appBundleId: String
    public let isStreaming: @Sendable () async -> Bool
    public var sheetTimeout: Duration = .seconds(6)
    public var frameTimeout: Duration = .seconds(12)
    public var pollInterval: Duration = .milliseconds(400)
    public var settle: Duration = .milliseconds(800)

    public init(bridge: any AgentBridge, appBundleId: String, isStreaming: @escaping @Sendable () async -> Bool) {
        self.bridge = bridge
        self.appBundleId = appBundleId
        self.isStreaming = isStreaming
    }

    /// Accepts the leftover "Live Broadcast ... has stopped" alert with OK. Returns true if one was dismissed.
    @discardableResult
    public func dismissStoppedAlert() async -> Bool {
        guard let all = try? await UIActions.elements(bridge) else { return false }
        let stopped = all.contains { e in e.texts.contains { $0.lowercased().contains("has stopped") } }
        guard stopped else { return false }
        return (try? await UIActions.tapVisible(["OK"], type: "Button", bridge: bridge, elements: all)) != nil
    }

    public func start() async throws -> String {
        if await isStreaming() { return "The screen is already shared." }
        if (try? await bridge.isLocked()) == true {
            try? await bridge.unlock()
            if (try? await bridge.isLocked()) == true { throw HubError.locked }
        }
        await dismissStoppedAlert()
        let previous = (try? await bridge.activeAppBundleId()) ?? nil

        try await bridge.activateApp(bundleId: appBundleId)
        try? await Task.sleep(for: settle)
        try await tapPicker()

        // Wait for the system sheet and tap its start button.
        let clock = ContinuousClock()
        let sheetDeadline = clock.now + sheetTimeout
        var tappedStart = false
        while clock.now < sheetDeadline {
            if let _ = try? await UIActions.tapVisible(Self.startLabels, type: "Button", bridge: bridge) {
                tappedStart = true
                break
            }
            try? await Task.sleep(for: pollInterval)
        }
        guard tappedStart else {
            throw HubError("The Start Sharing sheet did not appear on the iPad. Take a screenshot to see what is on screen.")
        }

        // Wait for the first frames on the Mac.
        let frameDeadline = clock.now + frameTimeout
        var streaming = false
        while clock.now < frameDeadline {
            if await isStreaming() { streaming = true; break }
            try? await Task.sleep(for: pollInterval)
        }

        // The system Screen Sharing panel ("Device Mirroring 00:17", Stop Sharing) can stay up: close it.
        if streaming { await dismissSharingPanel() }

        // Go back to what the user had in front.
        if let previous, previous != appBundleId, previous != Self.springboard {
            try? await bridge.activateApp(bundleId: previous)
        }
        guard streaming else {
            throw HubError("Start Sharing was tapped, but no screen picture arrived within \(frameTimeout.components.seconds) seconds. Check that the iPad app is paired and the Mac is on the same Wi-Fi.")
        }
        return "Screen sharing started."
    }

    /// Closes the Screen Sharing panel by tapping outside it (no Home press). Returns true when it is gone.
    @discardableResult
    public func dismissSharingPanel() async -> Bool {
        for _ in 0..<2 {
            guard let all = try? await UIActions.elements(bridge),
                  let stop = Self.stopLabels.lazy.compactMap({ UITreeTrimmer.find($0, type: "Button", in: all).first }).first else { return true }
            guard let size = try? await bridge.windowSize() else { return false }
            let p = Self.pointOutsidePanel(stopButton: stop, screen: size)
            try? await bridge.tap(x: p.x, y: p.y)
            try? await Task.sleep(for: settle)
        }
        guard let all = try? await UIActions.elements(bridge) else { return false }
        return !Self.stopLabels.contains { !UITreeTrimmer.find($0, type: "Button", in: all).isEmpty }
    }

    /// A harmless point away from the panel: the status bar row at the top, on the side away from the panel's button
    /// (or the middle of the top edge when the button is low on the screen).
    public static func pointOutsidePanel(stopButton e: UITreeTrimmer.Element, screen: CGSizeValue) -> (x: Double, y: Double) {
        if e.y > screen.height * 0.25 { return (screen.width / 2, 6) }
        return (e.centerX > screen.width / 2 ? screen.width * 0.1 : screen.width * 0.9, 6)
    }

    private func tapPicker() async throws {
        if let id = (try? await bridge.findElements(using: "accessibility id", value: Self.pickerIdentifier))?.first {
            try await bridge.click(elementId: id)
            return
        }
        if try await UIActions.tapVisible(Self.pickerFallbackLabels, bridge: bridge) != nil { return }
        throw HubError("Could not find the broadcast button in the iPad app. Open Device Mirroring on the iPad and make sure it is paired.")
    }
}
