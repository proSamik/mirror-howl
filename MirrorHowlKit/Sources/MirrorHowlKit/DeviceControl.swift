import Foundation

/// Hardware buttons the Mac can press.
public enum DeviceButton: String, Sendable, CaseIterable {
    case home, volumeUp, volumeDown
}

/// A Sendable size (CGSize is fine too, but this keeps the API free of CoreGraphics).
public struct CGSizeValue: Sendable, Equatable {
    public var width: Double
    public var height: Double
    public init(width: Double, height: Double) { self.width = width; self.height = height }
}

/// An app installed on the device.
public struct InstalledApp: Codable, Sendable, Equatable {
    public var bundleId: String
    public var name: String
    public var running: Bool
    public init(bundleId: String, name: String, running: Bool) { self.bundleId = bundleId; self.name = name; self.running = running }
}

/// The device's CoreDevice services other than touch, over the same tunnel (Apps/MirrorHowlMac/CoreDeviceServices.swift).
public protocol DeviceServices: Sendable {
    /// Opens the app, or brings it to the front.
    func launchApp(bundleId: String) async throws
    func installedApps() async throws -> [InstalledApp]
    /// Text on the clipboard, or nil when it holds none.
    func clipboardText() async throws -> String?
    func setClipboardText(_ text: String) async throws
    /// PNG of the screen, upright, at the panel's resolution.
    func screenshotPNG() async throws -> Data
    func isLocked() async throws -> Bool
    /// How the front interface is turned (SpringBoard).
    func interfaceOrientation() async throws -> InterfaceOrientation
    /// How the device itself is turned.
    func deviceOrientation() async throws -> DeviceOrientationState
    /// Turns the device 90 degrees and returns its new orientation.
    @discardableResult func rotate(_ step: RotationStep) async throws -> DeviceOrientationState
}

/// Control of one device, entirely through iOS 27's CoreDevice developer services: touches, buttons and keys through
/// fast touch (the HID injector), everything else through `services`. Positions are device points in the current
/// orientation; `geometry` gives the screen size and orientation to convert them for the panel.
public struct DeviceControl: Sendable {
    public let touch: (any TouchInjector)?
    public let services: (any DeviceServices)?
    public let geometry: @Sendable () async -> (size: CGSizeValue, orientation: InterfaceOrientation)
    /// Why input does not work yet (fast touch connecting, not set up...), said when an action needs it.
    public let notReady: @Sendable () async -> String
    /// Told about each tap and swipe (device points) as it is sent: a Demo recording shows agents' touches too.
    public var onGesture: (@Sendable (AgentGesture) -> Void)?

    /// A touch an agent made, for touch marks.
    public enum AgentGesture: Sendable, Equatable {
        case tap(x: Double, y: Double, seconds: Double)
        case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, seconds: Double)
    }

    public init(touch: (any TouchInjector)?, services: (any DeviceServices)?,
                geometry: @escaping @Sendable () async -> (size: CGSizeValue, orientation: InterfaceOrientation),
                notReady: @escaping @Sendable () async -> String = { "Fast touch isn't ready for this device." }) {
        self.touch = touch
        self.services = services
        self.geometry = geometry
        self.notReady = notReady
    }

    /// The injector, when it is connected.
    func injector() async throws -> any TouchInjector {
        guard let touch, await touch.isReady() else { throw HubError(await notReady()) }
        return touch
    }

    /// The CoreDevice services (iPhone and iPad). A device whose control works but has no such services (Android)
    /// says so, rather than that its control is off.
    func service(_ what: String = "This") async throws -> any DeviceServices {
        guard let services else {
            if let touch, await touch.isReady() { throw HubError("\(what) isn't available on this device.") }
            throw HubError(await notReady())
        }
        guard await touch?.isReady() ?? true else { throw HubError(await notReady()) }
        return services
    }

    /// For tool replies: "fast touch (CoreDevice)", or "nothing" while it is not ready.
    public func inputPathName() async -> String {
        guard let touch, await touch.isReady() else { return "nothing" }
        return touch.injectorName
    }

    public func isReady() async -> Bool { await touch?.isReady() ?? false }

    /// Screen size in points in the current orientation.
    public func screenSize() async -> CGSizeValue { await geometry().size }

    private func native(_ x: Double, _ y: Double) async -> (x: Double, y: Double) {
        let g = await geometry()
        return NativeTouch.normalized(x: x, y: y, size: g.size, orientation: g.orientation)
    }

    // MARK: Touch, buttons, keys

    public func tap(x: Double, y: Double) async throws {
        let f = try await injector()
        let n = await native(x, y)
        onGesture?(.tap(x: x, y: y, seconds: 0.03))
        try await f.tap(nx: n.x, ny: n.y, hold: 0.03)
    }

    public func doubleTap(x: Double, y: Double) async throws {
        let f = try await injector()
        let n = await native(x, y)
        onGesture?(.tap(x: x, y: y, seconds: 0.03))
        try await f.tap(nx: n.x, ny: n.y, hold: 0.03)
        try await Task.sleep(for: .milliseconds(60))
        onGesture?(.tap(x: x, y: y, seconds: 0.03))
        try await f.tap(nx: n.x, ny: n.y, hold: 0.03)
    }

    public func longPress(x: Double, y: Double, seconds: Double) async throws {
        let f = try await injector()
        let n = await native(x, y)
        onGesture?(.tap(x: x, y: y, seconds: seconds))
        try await f.tap(nx: n.x, ny: n.y, hold: seconds)
    }

    public func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, seconds: Double) async throws {
        let ms = Int(max(0.05, seconds) * 1000)
        onGesture?(.swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, seconds: Double(ms) / 1000))
        try await performTouch([.move(x: fromX, y: fromY, ms: 0), .down, .move(x: toX, y: toY, ms: ms), .up])
    }

    /// A one-finger gesture as real HID touches, interpolated so long moves look continuous (about every 16 ms).
    public func performTouch(_ steps: [TouchStep]) async throws {
        let f = try await injector()
        let g = await geometry()
        let points = NativeTouch.path(from: steps, size: g.size, orientation: g.orientation)
        guard let first = points.first else { return }
        var dense: [NativeTouch.Point] = [first]
        for p in points.dropFirst() {
            let last = dense[dense.count - 1]
            let n = max(1, Int((p.ms - last.ms) / 16))
            for i in 1...n {
                let t = Double(i) / Double(n)
                dense.append(.init(x: last.x + (p.x - last.x) * t, y: last.y + (p.y - last.y) * t, ms: last.ms + (p.ms - last.ms) * t))
            }
        }
        try await f.path(dense, edge: NativeTouch.edge(nx: first.x, ny: first.y))
    }

    public func press(_ button: DeviceButton) async throws {
        try await injector().button(HIDButton(button), hold: 0.05)
    }

    /// An action the platform does itself (Android). False on iPhone and iPad.
    public func globalAction(_ name: String) async throws -> Bool {
        guard let touch, await touch.isReady() else { return false }
        return try await touch.globalAction(name)
    }

    /// The real elements on screen when the platform has them (Android), else nil.
    public func accessibilityItems() async throws -> [ScreenTextItem]? {
        guard let touch, await touch.isReady() else { return nil }
        return try await touch.accessibilityItems()
    }

    /// The side (power) button: locks the device.
    public func lock() async throws {
        try await injector().button(.lock, hold: 0.05)
    }

    /// Types into the focused field as hardware key presses. "\n" is Return, "\t" Tab, "\u{8}" Delete.
    public func typeText(_ text: String) async throws {
        // Android types text itself; a "\n" at the end presses the keyboard's action key.
        let submit = text.hasSuffix("\n")
        if try await injector().inputText(submit ? String(text.dropLast()) : text, submit: submit) { return }
        let strokes = try HIDKeyboard.strokes(for: text)
        try await injector().keys(strokes)
    }

    public func pressShortcut(key: String, modifiers: [KeyModifier]) async throws {
        let stroke = try HIDKeyboard.shortcut(key: key, modifiers: modifiers)
        try await injector().keys([stroke])
    }

    // MARK: Services

    /// Opens an app: CoreDevice on iPhone and iPad; on Android the phone opens it itself (a global action through its
    /// accessibility service, the same path as taps), by package name.
    public func launchApp(bundleId: String) async throws {
        if services == nil, let touch {
            guard await touch.isReady() else { throw HubError(await notReady()) }
            if try await touch.globalAction(AndroidInjector.openAppAction(bundleId)) { return }
        }
        try await service("Opening apps").launchApp(bundleId: bundleId)
    }
    public func installedApps() async throws -> [InstalledApp] { try await service("Listing apps").installedApps() }
    public func clipboardText() async throws -> String? { try await service("The clipboard").clipboardText() }
    public func setClipboardText(_ text: String) async throws { try await service("The clipboard").setClipboardText(text) }
    public func screenshotPNG() async throws -> Data { try await service("A screenshot from the device").screenshotPNG() }
    public func isLocked() async throws -> Bool { try await service("The lock state").isLocked() }
    /// SpringBoard's interface orientation on iPhone and iPad; on Android the screen's shape (its frames are upright).
    public func orientation() async throws -> InterfaceOrientation {
        if services == nil, let touch, await touch.isReady() { return await geometry().orientation }
        return try await service("The orientation").interfaceOrientation()
    }

    /// Turns the screen. iPhone and iPad: the device is turned through CoreDevice. Android: the phone turns its own
    /// screen (a `rotate` global action, docs/android.md) and answers with an error when it can't.
    public func rotate(to target: InterfaceOrientation?) async throws -> Rotation.Outcome {
        if services == nil, let touch {
            guard await touch.isReady() else { throw HubError(await notReady()) }
            let before = await geometry().orientation
            let wanted = target ?? Rotation.toggled(before)
            if wanted == before { return .unchanged(wanted) }
            if try await touch.globalAction(AndroidInjector.rotateAction(target)) { return .rotated(wanted) }
        }
        return try await Rotation.rotate(to: target, services: service("Rotating"))
    }
}
