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
    /// The fast path, tried right after the picker opens: tap the sheet's Start where it was found before on this
    /// model, as soon as the device app reports the sheet. Returns the point it tapped, or nil when it could not.
    public var quickStart: (@Sendable () async -> (x: Double, y: Double)?)?
    /// After the fast path's tap the sheet is checked every `quickRetryInterval` for `quickRetryWindow`, and tapped
    /// again while its Start button still shows (the tap met the sheet before it took touches). Never blindly: the
    /// button turns into Stop Sharing at once, and a second tap there cancels sharing (seen on iPhone, iOS 27).
    public var quickRetryInterval: Duration = .milliseconds(100)
    public var quickRetryWindow: Duration = .milliseconds(1500)
    /// How long after a tap the sheet is read, so the picture shows what the tap did.
    public var quickTapSettle: Duration = .milliseconds(150)
    /// The device is known to be unlocked (its user just tapped Start Sharing in the app): the lock check, a CoreDevice
    /// round trip of about 170 ms on iPhone, is skipped so it does not hold the tap back.
    public var knownUnlocked = false
    /// How long the fast path waits for the picture after its tap (the countdown plus the connection).
    public var quickWait: Duration = .seconds(5)
    /// Told where the slow path's tap started sharing, so the next start can use the fast path.
    public var onStartedByTap: (@Sendable (_ x: Double, _ y: Double) async -> Void)?
    /// Return as soon as the picture arrives and close the leftover sharing panel (and go back to the previous app)
    /// afterwards, instead of waiting for that (about 1 to 2 s more).
    public var finishInBackground = false
    /// How often the picture is checked once the sheet shows Stop Sharing (the tap took; iOS counts down and the
    /// broadcast connects): the screen is not read any more then, a read takes a second and would delay the reply.
    public var streamPoll: Duration = .milliseconds(50)

    public init(control: DeviceControl, openPicker: @escaping @Sendable () async throws -> Void,
                readScreen: @escaping @Sendable () async throws -> [ScreenTextItem],
                isStreaming: @escaping @Sendable () async -> Bool, appInFront: @escaping @Sendable () async -> Bool) {
        self.control = control
        self.openPicker = openPicker
        self.readScreen = readScreen
        self.isStreaming = isStreaming
        self.appInFront = appInFront
    }

    /// iOS's "Live Broadcast to Mirror Howl has stopped due to: ..." alert. On iPhone the sentence wraps, so "has" and
    /// "stopped" can be on two lines: the lines are read together.
    public static func isStoppedAlert(_ items: [ScreenTextItem]) -> Bool {
        let all = ScreenText.readingOrder(items).map { ScreenText.normalized($0.text) }.joined(separator: " ")
        return all.contains("has stopped") || all.contains("stopped due to")
    }

    /// The first item whose whole text is one of `labels`: a button, not a sentence that mentions it.
    public static func button(_ labels: [String], in items: [ScreenTextItem]) -> ScreenTextItem? {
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
        if !knownUnlocked, (try? await control.isLocked()) == true { throw HubError.locked }
        let wasInFront = await appInFront()
        try await openPicker()
        let clock = ContinuousClock()
        if let quickStart, let point = await quickStart() {
            let confirmed = await confirmQuick(at: point)
            // iOS counts down about 3 s after Start before the broadcast connects. When the sheet already showed Stop
            // Sharing the tap took: wait for the picture alone, for the whole timeout.
            let until = clock.now + (confirmed.took ? timeout : quickWait)
            while clock.now < until {
                if await isStreaming() { return await finish(wasInFront: wasInFront) }
                try? await Task.sleep(for: streamPoll)
            }
        }

        // Watch the screen until the picture arrives: tap the sheet's start button (again if the sheet is still up a
        // while later), and accept a leftover "Live Broadcast ... has stopped" alert, which swallows the picker, so
        // the picker is opened again after it.
        let deadline = clock.now + timeout
        var lastTap: ContinuousClock.Instant?
        var lastTapPoint: (x: Double, y: Double)?
        var alertTaps = 0
        var streaming = false
        // The last read's error while reads fail: then the sheet may well be up, the Mac just could not read it.
        var readFailure: Error?
        // The sheet showed Stop Sharing: sharing is starting, only the picture is awaited.
        var starting = false
        while clock.now < deadline {
            if await isStreaming() { streaming = true; break }
            if starting { try? await Task.sleep(for: streamPoll); continue }
            let items: [ScreenTextItem]
            guard let read = await readUnlessStreaming() else { streaming = true; break }
            switch read {
            case .success(let found): items = found; readFailure = nil
            case .failure(let error): items = []; readFailure = error
            }
            if await isStreaming() { streaming = true; break }
            if Self.sheetButton(Self.stopLabels, in: items) != nil { starting = true; continue }
            if Self.isStoppedAlert(items) {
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
                lastTapPoint = (start.centerX, start.centerY)
            } else {
                try? await Task.sleep(for: pollInterval)
            }
        }
        guard streaming else {
            if lastTap == nil, !starting, let readFailure {
                throw HubError("The Mac could not read the device's screen to find Start Sharing (\(readFailure.localizedDescription)). Tap Start Sharing on the device.")
            }
            throw HubError(lastTap == nil && !starting
                ? "The Start Sharing sheet did not appear on the device. Take a screenshot to see what is on screen."
                : "Start Sharing was tapped, but no screen picture arrived. Check that the device app is paired and the Mac is on the same Wi-Fi.")
        }
        if let p = lastTapPoint { await onStartedByTap?(p.x, p.y) }
        return await finish(wasInFront: wasInFront)
    }

    /// Taps the fast path's point again while the sheet still shows its Start button, every `quickRetryInterval`
    /// for `quickRetryWindow`. Returns the number of taps added. Stops when the sheet shows Stop Sharing (the tap
    /// took) or the picture arrives.
    @discardableResult
    func confirmQuickTap(at point: (x: Double, y: Double)) async -> Int {
        await confirmQuick(at: point).retaps
    }

    /// `confirmQuickTap`, also saying whether the tap took (the sheet showed Stop Sharing, or the picture arrived).
    func confirmQuick(at point: (x: Double, y: Double)) async -> (retaps: Int, took: Bool) {
        let clock = ContinuousClock()
        let until = clock.now + quickRetryWindow
        var lastTap = clock.now
        var retaps = 0
        while clock.now < until {
            try? await Task.sleep(for: quickRetryInterval)
            if await isStreaming() { return (retaps, true) }
            guard clock.now - lastTap >= quickTapSettle else { continue }
            // A read takes about 1 s on an iPhone before the broadcast runs (a CoreDevice screenshot and text
            // recognition): one that started inside the window still counts.
            guard let read = await readUnlessStreaming() else { return (retaps, true) }
            let items = (try? read.get()) ?? []
            if Self.sheetButton(Self.stopLabels, in: items) != nil { return (retaps, true) }
            guard Self.sheetButton(Self.startLabels, in: items) != nil, !(await isStreaming()) else { continue }
            try? await control.tap(x: point.x, y: point.y)
            lastTap = clock.now
            retaps += 1
        }
        return (retaps, false)
    }

    /// Reads the screen, unless the picture arrives first (nil): a read takes about a second on a device (a CoreDevice
    /// screenshot and text recognition) and cannot be cut short, so it is left to finish on its own and its answer is
    /// dropped. Checked every `streamPoll`.
    func readUnlessStreaming() async -> Result<[ScreenTextItem], Error>? {
        let box = ReadBox()
        let read = readScreen
        Task {
            do { box.set(.success(try await read())) } catch { box.set(.failure(error)) }
        }
        while true {
            if let done = box.value { return done }
            if await isStreaming() { return nil }
            try? await Task.sleep(for: streamPoll)
        }
    }

    /// Sharing runs: close the leftover panel and go back to the app that was in front (afterwards, with
    /// `finishInBackground`).
    private func finish(wasInFront: Bool) async -> String {
        if finishInBackground {
            let flow = self
            Task { _ = await flow.cleanUp(wasInFront: wasInFront) }
            return wasInFront ? "Screen sharing started. The sharing panel closes in about a second."
                : "Screen sharing started. The sharing panel closes and the previous app comes back in about a second."
        }
        return await cleanUp(wasInFront: wasInFront)
    }

    private func cleanUp(wasInFront: Bool) async -> String {
        await dismissSharingPanel()
        if !wasInFront {
            try? await control.performTouch(SystemGestures.previousApp(await control.screenSize()))
            return "Screen sharing started. Went back to the previous app."
        }
        return "Screen sharing started."
    }

    /// Closes the system's sharing panel (its Stop Sharing button is still up) by tapping outside it. On iPhone the panel
    /// can ignore that tap (seen on iOS 27); Home then closes it and leaves the app below as it was.
    func dismissSharingPanel() async {
        for attempt in 0..<3 {
            try? await Task.sleep(for: settle)
            guard let stop = Self.sheetButton(Self.stopLabels, in: (try? await readScreen()) ?? []) else { return }
            if attempt == 0 {
                let p = Self.pointOutsidePanel(stopButton: stop, screen: await control.screenSize())
                try? await control.tap(x: p.x, y: p.y)
            } else {
                try? await control.press(.home)
            }
        }
    }

    /// A harmless point on the dimmed background away from the panel: high on the screen when the panel's button is
    /// low, else low. Not the status bar: on iPhone its middle is the Dynamic Island.
    public static func pointOutsidePanel(stopButton e: ScreenTextItem, screen: CGSizeValue) -> (x: Double, y: Double) {
        (screen.width / 2, e.centerY > screen.height / 2 ? screen.height * 0.12 : screen.height * 0.88)
    }
}

/// The answer of a screen read that may be dropped.
final class ReadBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Result<[ScreenTextItem], Error>?
    var value: Result<[ScreenTextItem], Error>? { lock.withLock { _value } }
    func set(_ v: Result<[ScreenTextItem], Error>) { lock.withLock { _value = v } }
}
