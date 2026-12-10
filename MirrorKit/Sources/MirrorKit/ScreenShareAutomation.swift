import Foundation

/// Starts the device's screen broadcast with no touch on the device: the device app comes to the front and opens its
/// own broadcast picker, text recognition finds "Start Sharing" in the system sheet and fast touch taps it, then the
/// leftover sharing panel is closed and the device goes back to the app that was in front.
public struct ScreenShareAutomation: Sendable {
    /// The system sheet's button: "Start Sharing" on iOS 27, "Start Broadcast" before.
    public static let startLabels = ["Start Sharing", "Start Broadcast"]
    /// The sheet's stop button, visible while the panel stays open after starting.
    public static let stopLabels = ["Stop Sharing", "Stop Broadcast"]
    /// The sheet's title, above its buttons.
    public static let titleLabels = ["Screen Sharing", "Screen Broadcast"]

    public let control: DeviceControl
    /// Brings the device app to the front and has it open its broadcast picker.
    public let openPicker: @Sendable () async throws -> Void
    /// Text on the newest screen picture (a CoreDevice screenshot until the stream runs).
    public let readScreen: @Sendable () async throws -> [ScreenTextItem]
    public let isStreaming: @Sendable () async -> Bool
    /// The device app is in front (then there is nothing to go back to).
    public let appInFront: @Sendable () async -> Bool
    /// The whole wait: the sheet, the tap and the first picture.
    public var timeout: Duration = .seconds(30)
    /// Tap Start again when the sheet is still up this long after a tap (the tap met an animation or an alert).
    public var retapAfter: Duration = .seconds(3)
    public var pollInterval: Duration = .milliseconds(300)
    public var settle: Duration = .milliseconds(700)

    public init(control: DeviceControl, openPicker: @escaping @Sendable () async throws -> Void,
                readScreen: @escaping @Sendable () async throws -> [ScreenTextItem],
                isStreaming: @escaping @Sendable () async -> Bool, appInFront: @escaping @Sendable () async -> Bool) {
        self.control = control
        self.openPicker = openPicker
        self.readScreen = readScreen
        self.isStreaming = isStreaming
        self.appInFront = appInFront
    }

    /// The first item whose whole text is one of `labels`: a button, not a sentence that mentions it.
    static func button(_ labels: [String], in items: [ScreenTextItem]) -> ScreenTextItem? {
        let wanted = Set(labels.map(ScreenText.normalized))
        return ScreenText.readingOrder(items).first { wanted.contains(ScreenText.normalized($0.text)) }
    }

    /// A button of the system sheet: the nearest one below the sheet's title. The device app has Start Sharing and
    /// Stop Sharing buttons of its own, which must not be taken for the sheet's.
    static func sheetButton(_ labels: [String], in items: [ScreenTextItem]) -> ScreenTextItem? {
        guard let title = button(titleLabels, in: items) else { return nil }
        let wanted = Set(labels.map(ScreenText.normalized))
        return items.filter { wanted.contains(ScreenText.normalized($0.text)) && $0.centerY > title.centerY }.min { $0.centerY < $1.centerY }
    }

    public func start() async throws -> String {
        if await isStreaming() { return "The screen is already shared." }
        if (try? await control.isLocked()) == true { throw HubError.locked }
        let wasInFront = await appInFront()
        try await openPicker()

        // Watch the screen until the picture arrives: tap the sheet's start button (again if the sheet is still up a
        // while later), and accept a leftover "Live Broadcast ... has stopped" alert, which swallows the picker, so
        // the picker is opened again after it.
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var lastTap: ContinuousClock.Instant?
        var alertTaps = 0
        var streaming = false
        while clock.now < deadline {
            if await isStreaming() { streaming = true; break }
            let items = (try? await readScreen()) ?? []
            if await isStreaming() { streaming = true; break }
            if items.contains(where: { ScreenText.normalized($0.text).contains("has stopped") }) {
                // Tap OK; when it is not read or the alert stays (seen on iPhone: it can ignore touches), Home
                // closes it. Either way the picker is opened again.
                if let ok = Self.button(["OK"], in: items), alertTaps == 0 {
                    try await control.tap(x: ok.centerX, y: ok.centerY)
                } else {
                    try await control.press(.home)
                }
                alertTaps += 1
                try? await Task.sleep(for: settle)
                try await openPicker()
            } else if let start = Self.sheetButton(Self.startLabels, in: items), lastTap.map({ clock.now - $0 > retapAfter }) ?? true {
                try await control.tap(x: start.centerX, y: start.centerY)
                lastTap = clock.now
            } else {
                try? await Task.sleep(for: pollInterval)
            }
        }
        guard streaming else {
            throw HubError(lastTap == nil
                ? "The Start Sharing sheet did not appear on the device. Take a screenshot to see what is on screen."
                : "Start Sharing was tapped, but no screen picture arrived. Check that the device app is paired and the Mac is on the same Wi-Fi.")
        }
        await dismissSharingPanel()
        if !wasInFront {
            try? await control.performTouch(SystemGestures.previousApp(await control.screenSize()))
            return "Screen sharing started. Went back to the previous app."
        }
        return "Screen sharing started."
    }

    /// Closes the system's sharing panel (its Stop Sharing button is still up) by tapping outside it.
    func dismissSharingPanel() async {
        for _ in 0..<2 {
            try? await Task.sleep(for: settle)
            guard let stop = Self.sheetButton(Self.stopLabels, in: (try? await readScreen()) ?? []) else { return }
            let p = Self.pointOutsidePanel(stopButton: stop, screen: await control.screenSize())
            try? await control.tap(x: p.x, y: p.y)
        }
    }

    /// A harmless point on the dimmed background away from the panel: high on the screen when the panel's button is
    /// low, else low. Not the status bar: on iPhone its middle is the Dynamic Island.
    public static func pointOutsidePanel(stopButton e: ScreenTextItem, screen: CGSizeValue) -> (x: Double, y: Double) {
        (screen.width / 2, e.centerY > screen.height / 2 ? screen.height * 0.12 : screen.height * 0.88)
    }
}
