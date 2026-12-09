import Foundation

/// Fast touch through iOS 27's CoreDevice HID services ("com.apple.coredevice.hid.indigo"): about 30 ms per tap
/// against about 1.3 s through WebDriverAgent. Positions are 0...1 in the panel's NATIVE portrait orientation.
public protocol TouchInjector: Sendable {
    /// For logs and tool replies, e.g. "fast touch (CoreDevice)".
    var injectorName: String { get }
    func isReady() async -> Bool
    func tap(nx: Double, ny: Double, hold: Double) async throws
    /// One finger along a path: (x, y, milliseconds since start), native 0...1. `edge` marks an edge swipe.
    func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws
    func button(_ name: HIDButton, hold: Double) async throws
}

public enum HIDButton: String, Sendable, CaseIterable {
    case home, lock, volumeUp, volumeDown

    /// HID consumer page (0x0C) usages: Menu (home), Power (lock), Volume Increment, Volume Decrement.
    public var usage: (page: Int, code: Int) {
        switch self {
        case .home: return (0x0C, 0x40)
        case .lock: return (0x0C, 0x30)
        case .volumeUp: return (0x0C, 0xE9)
        case .volumeDown: return (0x0C, 0xEA)
        }
    }

    public init(_ b: DeviceButton) {
        switch b {
        case .home: self = .home
        case .volumeUp: self = .volumeUp
        case .volumeDown: self = .volumeDown
        }
    }
}

public enum NativeTouch {
    public struct Point: Codable, Sendable, Equatable {
        public var x: Double, y: Double, ms: Double
        public init(x: Double, y: Double, ms: Double) { self.x = x; self.y = y; self.ms = ms }
    }

    /// Edge of the native panel a swipe starts on (system gestures need it).
    public enum Edge: Int, Codable, Sendable { case none = 0, top = 1, left = 2, bottom = 3, right = 4 }

    /// A point in device points (current orientation, as WebDriverAgent uses) to the native portrait 0...1 space.
    /// `size` is the screen in points in the current orientation. Matches the landscape mapping verified on the iPad:
    /// in "LANDSCAPE" (landscapeRight) x = y_port and y = W_port - x_port.
    public static func normalized(x: Double, y: Double, size: CGSizeValue, orientation: InterfaceOrientation) -> (x: Double, y: Double) {
        let u = size.width > 0 ? x / size.width : 0, v = size.height > 0 ? y / size.height : 0
        let r: (Double, Double)
        switch orientation {
        case .portrait: r = (u, v)
        case .portraitUpsideDown: r = (1 - u, 1 - v)
        case .landscapeRight: r = (1 - v, u)
        case .landscapeLeft: r = (v, 1 - u)
        }
        return (min(max(r.0, 0), 1), min(max(r.1, 0), 1))
    }

    /// The native edge a point sits on (within 2.5%), for edge swipes.
    public static func edge(nx: Double, ny: Double) -> Edge {
        let m = 0.025
        if ny >= 1 - m { return .bottom }
        if ny <= m { return .top }
        if nx <= m { return .left }
        if nx >= 1 - m { return .right }
        return .none
    }

    /// Gesture steps (device points) to a timed native path. Pauses keep the finger still.
    public static func path(from steps: [TouchStep], size: CGSizeValue, orientation: InterfaceOrientation) -> [Point] {
        var out: [Point] = []
        var t = 0.0
        var cur: (Double, Double)?
        var down = false
        for step in steps {
            switch step {
            case .move(let x, let y, let ms):
                let n = normalized(x: x, y: y, size: size, orientation: orientation)
                t += Double(ms)
                if down { out.append(Point(x: n.x, y: n.y, ms: t)) }
                cur = n
            case .down:
                if let c = cur { out.append(Point(x: c.0, y: c.1, ms: t)); down = true }
            case .pause(let ms):
                t += Double(ms)
                if down, let c = cur { out.append(Point(x: c.0, y: c.1, ms: t)) }
            case .up:
                down = false
            }
        }
        return out
    }
}

/// The device's control, routed per action: touches and hardware buttons through fast CoreDevice HID when it is
/// ready, everything else (and everything when it is not) through WebDriverAgent.
public struct CompositeBridge: AgentBridge {
    public let wda: (any AgentBridge)?
    public let fast: (any TouchInjector)?
    /// Screen size in points and orientation, for converting positions (from WebDriverAgent or the stream).
    public let geometry: @Sendable () async -> (size: CGSizeValue, orientation: InterfaceOrientation)

    public init(wda: (any AgentBridge)?, fast: (any TouchInjector)?,
                geometry: @escaping @Sendable () async -> (size: CGSizeValue, orientation: InterfaceOrientation)) {
        self.wda = wda
        self.fast = fast
        self.geometry = geometry
    }

    private func fastReady() async -> (any TouchInjector)? {
        guard let fast, await fast.isReady() else { return nil }
        return fast
    }

    /// Fast touch failed (no answer within about 1 s, tunnel down): use WebDriverAgent if there is one, else report it.
    private func fallback(_ error: Error) throws -> any AgentBridge {
        guard let wda else { throw error }
        return wda
    }

    private func needWDA() throws -> any AgentBridge {
        guard let wda else { throw HubError("This needs the Agent Bridge (WebDriverAgent), which is not set up for this device.") }
        return wda
    }

    public func hasFastTouch() async -> Bool { await fastReady() != nil }

    public func inputPathName() async -> String { await fastReady()?.injectorName ?? (wda == nil ? "nothing" : "Agent Bridge") }

    public func tap(x: Double, y: Double) async throws {
        if let f = await fastReady() {
            let g = await geometry()
            let n = NativeTouch.normalized(x: x, y: y, size: g.size, orientation: g.orientation)
            do { return try await f.tap(nx: n.x, ny: n.y, hold: 0.03) } catch { return try await fallback(error).tap(x: x, y: y) }
        }
        try await needWDA().tap(x: x, y: y)
    }

    public func doubleTap(x: Double, y: Double) async throws {
        if let f = await fastReady() {
            let g = await geometry()
            let n = NativeTouch.normalized(x: x, y: y, size: g.size, orientation: g.orientation)
            do {
                try await f.tap(nx: n.x, ny: n.y, hold: 0.03)
                try await Task.sleep(for: .milliseconds(60))
                return try await f.tap(nx: n.x, ny: n.y, hold: 0.03)
            } catch { return try await fallback(error).doubleTap(x: x, y: y) }
        }
        try await needWDA().doubleTap(x: x, y: y)
    }

    public func longPress(x: Double, y: Double, seconds: Double) async throws {
        if let f = await fastReady() {
            let g = await geometry()
            let n = NativeTouch.normalized(x: x, y: y, size: g.size, orientation: g.orientation)
            do { return try await f.tap(nx: n.x, ny: n.y, hold: seconds) } catch { return try await fallback(error).longPress(x: x, y: y, seconds: seconds) }
        }
        try await needWDA().longPress(x: x, y: y, seconds: seconds)
    }

    public func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, seconds: Double) async throws {
        if await fastReady() != nil {
            let ms = Int(max(0.05, seconds) * 1000)
            return try await performTouch([.move(x: fromX, y: fromY, ms: 0), .down, .move(x: toX, y: toY, ms: ms), .up])
        }
        try await needWDA().swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, seconds: seconds)
    }

    /// System gestures (App Switcher, Control Center...) as real HID drags when possible; same shapes.
    public func performTouch(_ steps: [TouchStep]) async throws {
        if let f = await fastReady() {
            let g = await geometry()
            let points = NativeTouch.path(from: steps, size: g.size, orientation: g.orientation)
            guard let first = points.first else { return }
            // Interpolate long moves so the drag looks continuous (about every 16 ms).
            var dense: [NativeTouch.Point] = [first]
            for p in points.dropFirst() {
                let last = dense[dense.count - 1]
                let n = max(1, Int((p.ms - last.ms) / 16))
                for i in 1...n {
                    let t = Double(i) / Double(n)
                    dense.append(.init(x: last.x + (p.x - last.x) * t, y: last.y + (p.y - last.y) * t, ms: last.ms + (p.ms - last.ms) * t))
                }
            }
            do { return try await f.path(dense, edge: NativeTouch.edge(nx: first.x, ny: first.y)) } catch {
                return try await fallback(error).performActions(SystemGestures.actionsBody(steps))
            }
        }
        try await needWDA().performActions(SystemGestures.actionsBody(steps))
    }

    public func press(_ button: DeviceButton) async throws {
        if let f = await fastReady() {
            do { return try await f.button(HIDButton(button), hold: 0.05) } catch { return try await fallback(error).press(button) }
        }
        try await needWDA().press(button)
    }

    public func lock() async throws {
        if let f = await fastReady() {
            do { return try await f.button(.lock, hold: 0.05) } catch { return try await fallback(error).lock() }
        }
        try await needWDA().lock()
    }

    // Everything else goes to WebDriverAgent.
    public func status() async throws -> JSONValue { try await needWDA().status() }
    public func windowSize() async throws -> CGSizeValue {
        // With fast touch, the stream's size: no WebDriverAgent round trip before a gesture.
        if await fastReady() != nil { let g = await geometry(); if g.size.width > 1, g.size.height > 1 { return g.size } }
        if let wda { return try await wda.windowSize() }
        return await geometry().size
    }
    public func typeText(_ text: String) async throws { try await needWDA().typeText(text) }
    public func launchApp(bundleId: String) async throws { try await needWDA().launchApp(bundleId: bundleId) }
    public func activeApps() async throws -> JSONValue { try await needWDA().activeApps() }
    public func source() async throws -> JSONValue { try await needWDA().source() }
    public func orientation() async throws -> InterfaceOrientation? {
        if let wda { return try await wda.orientation() }
        return await geometry().orientation
    }
    public func activeAppBundleId() async throws -> String? { try await needWDA().activeAppBundleId() }
    public func activateApp(bundleId: String) async throws { try await needWDA().activateApp(bundleId: bundleId) }
    public func findElements(using: String, value: String) async throws -> [String] { try await needWDA().findElements(using: using, value: value) }
    public func click(elementId: String) async throws { try await needWDA().click(elementId: elementId) }
    public func getClipboard() async throws -> String { try await needWDA().getClipboard() }
    public func setClipboard(_ text: String) async throws { try await needWDA().setClipboard(text) }
    public func isLocked() async throws -> Bool { try await needWDA().isLocked() }
    public func unlock() async throws { try await needWDA().unlock() }
    public func setOrientation(_ o: InterfaceOrientation) async throws { try await needWDA().setOrientation(o) }
    public func performActions(_ body: JSONValue) async throws { try await needWDA().performActions(body) }
    public func pressShortcut(key: String, modifiers: [KeyModifier]) async throws { try await needWDA().pressShortcut(key: key, modifiers: modifiers) }
    public func screenshot() async throws -> Data { try await needWDA().screenshot() }
}
