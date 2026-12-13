import Foundation

// Android control (docs/android.md): the phone has no CoreDevice, so the Mac sends touches, gestures, global actions
// and text over the app's own connection, and the app's accessibility service carries them out. Coordinates are dp
// with the origin at the top left of the screen as it is held now.

public enum AndroidTouchPhase: UInt8, Sendable { case down = 0, move = 1, up = 2, cancel = 3 }

/// `touch` (0x60): u8 phase, u8 pointer, f32 x, f32 y (big-endian, dp).
public enum AndroidTouch {
    public static func payload(_ phase: AndroidTouchPhase, x: Double, y: Double, pointer: UInt8 = 0) -> Data {
        var out = Data([phase.rawValue, pointer])
        out.appendUInt32(Float(x).bitPattern)
        out.appendUInt32(Float(y).bitPattern)
        return out
    }

    public static func frame(_ phase: AndroidTouchPhase, x: Double, y: Double) -> Frame {
        Frame(type: .touch, payload: payload(phase, x: x, y: y))
    }
}

public struct AndroidGesture: Codable, Sendable, Equatable {
    public struct Point: Codable, Sendable, Equatable {
        /// Whole milliseconds from the start (the phone reads an integer).
        public var t: Int
        public var x: Double, y: Double
        public init(t: Double, x: Double, y: Double) { self.t = Int(t.rounded()); self.x = x; self.y = y }
    }
    public struct Stroke: Codable, Sendable, Equatable {
        public var points: [Point]
        public init(points: [Point]) { self.points = points }
    }
    public var id: UInt32
    public var strokes: [Stroke]
    public init(id: UInt32, strokes: [Stroke]) { self.id = id; self.strokes = strokes }
}

public struct AndroidGlobalAction: Codable, Sendable, Equatable {
    public var action: String
    public var id: UInt32
    public init(action: String, id: UInt32) { self.action = action; self.id = id }

    /// The Android action for a system action (nil: none, e.g. Spotlight).
    public static func name(for action: SystemAction) -> String? {
        switch action {
        case .home: "home"
        case .back: "back"
        case .appSwitcher: "recents"
        case .notificationCenter: "notifications"
        case .controlCenter: "quickSettings"
        case .lock: "lockScreen"
        case .spotlight: nil
        }
    }
}

public struct AndroidInputText: Codable, Sendable, Equatable {
    public var id: UInt32
    public var text: String
    public var replace: Bool
    public var submit: Bool
    public init(id: UInt32, text: String, replace: Bool = false, submit: Bool = false) {
        self.id = id; self.text = text; self.replace = replace; self.submit = submit
    }
}

public struct AndroidTreeRequest: Codable, Sendable, Equatable {
    public var id: UInt32
    public var maxNodes: Int
    public init(id: UInt32, maxNodes: Int = 1500) { self.id = id; self.maxNodes = maxNodes }
}

public struct AndroidControlResult: Codable, Sendable, Equatable {
    public var id: UInt32
    public var ok: Bool
    public var error: String?
    public init(id: UInt32, ok: Bool, error: String? = nil) { self.id = id; self.ok = ok; self.error = error }
}

public struct AndroidControlState: Codable, Sendable, Equatable {
    public var accessibility: Bool
    public var screenSharing: Bool
    public init(accessibility: Bool, screenSharing: Bool) { self.accessibility = accessibility; self.screenSharing = screenSharing }
}

/// `uiTree` (0x66): the windows' accessibility nodes. Only what agents use is decoded.
public struct AndroidUITree: Codable, Sendable {
    public struct Bounds: Codable, Sendable { public var x: Double, y: Double, w: Double, h: Double }
    public final class Node: Codable, @unchecked Sendable {
        public var bounds: Bounds?
        public var text: String?
        public var contentDescription: String?
        public var hint: String?
        public var viewId: String?
        public var clickable: Bool?
        public var editable: Bool?
        public var children: [Node]?
    }
    public struct Window: Codable, Sendable { public var root: Node? }
    public var id: UInt32
    public var error: String?
    public var windows: [Window]?

    /// Every labelled node, top window first, as screen items (dp) for tap_element and get_ui_tree. A node's label is
    /// its text, else its content description, hint or view id.
    public var items: [ScreenTextItem] {
        var out: [ScreenTextItem] = []
        func walk(_ n: Node) {
            let label = [n.text, n.contentDescription, n.hint, n.viewId].compactMap { $0 }.first { !$0.isEmpty }
            if let label, let b = n.bounds, b.w > 0, b.h > 0 {
                out.append(ScreenTextItem(text: label, x: b.x, y: b.y, width: b.w, height: b.h))
            }
            n.children?.forEach(walk)
        }
        windows?.compactMap(\.root).forEach(walk)
        return out
    }
}

/// Sends control to an Android phone and waits for its answers. Thread safe; `handle` takes the phone's frames.
public final class AndroidInjector: TouchInjector, @unchecked Sendable {
    public let injectorName = "accessibility (Android)"
    private let lock = NSLock()
    private var nextId: UInt32 = 1
    private var results: [UInt32: CheckedContinuation<AndroidControlResult, Error>] = [:]
    private var trees: [UInt32: CheckedContinuation<AndroidUITree, Error>] = [:]
    private var _send: (@Sendable (Frame) -> Void)?
    private var _controlOn = false
    private var _screenSize = CGSizeValue(width: 1, height: 1)

    public init() {}

    /// The screen in dp as held now, for normalized points (the Mac updates it when the picture turns).
    public var screenSize: CGSizeValue {
        get { lock.withLock { _screenSize } }
        set { lock.withLock { _screenSize = newValue } }
    }

    /// Where frames go: the app connection (nil while it is closed).
    public var send: (@Sendable (Frame) -> Void)? {
        get { lock.withLock { _send } }
        set { lock.withLock { _send = newValue } }
    }
    /// The phone's accessibility service is on (controlState).
    public var controlOn: Bool {
        get { lock.withLock { _controlOn } }
        set { lock.withLock { _controlOn = newValue } }
    }

    public func isReady() async -> Bool { controlOn && send != nil }

    /// A frame from the phone: true when it was an answer for this injector.
    @discardableResult
    public func handle(_ frame: Frame) -> Bool {
        switch frame.type {
        case .controlResult:
            guard let r = try? frame.decodeJSON(AndroidControlResult.self) else { return true }
            lock.withLock { results.removeValue(forKey: r.id) }?.resume(returning: r)
        case .uiTree:
            guard let t = try? frame.decodeJSON(AndroidUITree.self) else { return true }
            lock.withLock { trees.removeValue(forKey: t.id) }?.resume(returning: t)
        default:
            return false
        }
        return true
    }

    /// The connection closed: everything waiting fails.
    public func failAll(_ error: Error) {
        let (r, t) = lock.withLock { () -> ([CheckedContinuation<AndroidControlResult, Error>], [CheckedContinuation<AndroidUITree, Error>]) in
            defer { results.removeAll(); trees.removeAll() }
            return (Array(results.values), Array(trees.values))
        }
        r.forEach { $0.resume(throwing: error) }
        t.forEach { $0.resume(throwing: error) }
    }

    private func makeId() -> UInt32 { lock.withLock { defer { nextId &+= 1 }; return nextId } }

    private func sendOrThrow(_ frame: Frame) throws {
        guard let send else { throw HubError("The Mirror Howl app on the phone is not connected.") }
        send(frame)
    }

    /// Sends a request and waits for its `controlResult` (a gesture may take its whole duration).
    private func request(_ id: UInt32, _ frame: Frame, timeout: Double) async throws {
        let result: AndroidControlResult = try await withCheckedThrowingContinuation { cont in
            lock.withLock { results[id] = cont }
            do { try sendOrThrow(frame) } catch {
                lock.withLock { results.removeValue(forKey: id) }?.resume(throwing: error)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.lock.withLock { self?.results.removeValue(forKey: id) }?
                    .resume(throwing: HubError("The phone did not answer. Check that Mirror Howl control is on in Accessibility."))
            }
        }
        guard result.ok else { throw HubError(result.error ?? "The phone could not do that.") }
    }

    // MARK: Live touch (no answer)

    public func liveTouch(_ phase: AndroidTouchPhase, x: Double, y: Double) {
        send?(AndroidTouch.frame(phase, x: x, y: y))
    }

    // MARK: TouchInjector (normalized 0...1 points of the screen as held now)

    public func tap(nx: Double, ny: Double, hold: Double) async throws {
        let s = screenSize, x = nx * s.width, y = ny * s.height
        try await gesture([[.init(t: 0, x: x, y: y), .init(t: max(50, hold * 1000), x: x, y: y)]])
    }

    public func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws {
        let s = screenSize
        try await gesture([points.map { AndroidGesture.Point(t: $0.ms, x: $0.x * s.width, y: $0.y * s.height) }])
    }

    public func gesture(_ strokes: [[AndroidGesture.Point]]) async throws {
        let id = makeId()
        let duration = Double(strokes.flatMap { $0 }.map(\.t).max() ?? 0)
        try await request(id, .json(.gesture, AndroidGesture(id: id, strokes: strokes.map(AndroidGesture.Stroke.init))),
                          timeout: duration / 1000 + 5)
    }

    public func button(_ name: HIDButton, hold: Double) async throws {
        switch name {
        case .home: _ = try await globalAction("home")
        case .lock: _ = try await globalAction("lockScreen")
        case .volumeUp, .volumeDown: throw HubError("Volume buttons can't be pressed on Android yet.")
        }
    }

    public func keys(_ strokes: [KeyStroke]) async throws {
        throw HubError("Key presses aren't available on Android: use type_text.")
    }

    /// The global action that opens an app by package name (launch_app), see docs/android.md.
    public static func openAppAction(_ package: String) -> String { "openApp:" + package }

    /// The global action that turns the phone's screen: `rotate` flips portrait and landscape, `rotate:<side>` turns
    /// to one side (interface names: portrait, portraitUpsideDown, landscapeLeft, landscapeRight), see docs/android.md.
    public static func rotateAction(_ target: InterfaceOrientation?) -> String {
        target.map { "rotate:" + $0.rawValue } ?? "rotate"
    }

    public func globalAction(_ action: String) async throws -> Bool {
        let id = makeId()
        try await request(id, .json(.globalAction, AndroidGlobalAction(action: action, id: id)), timeout: 5)
        return true
    }

    public func inputText(_ text: String, submit: Bool) async throws -> Bool {
        let id = makeId()
        try await request(id, .json(.inputText, AndroidInputText(id: id, text: text, submit: submit)), timeout: 5)
        return true
    }

    public func accessibilityItems() async throws -> [ScreenTextItem]? {
        let id = makeId()
        let tree: AndroidUITree = try await withCheckedThrowingContinuation { cont in
            lock.withLock { trees[id] = cont }
            do { try sendOrThrow(.json(.getUITree, AndroidTreeRequest(id: id))) } catch {
                lock.withLock { trees.removeValue(forKey: id) }?.resume(throwing: error)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [weak self] in
                self?.lock.withLock { self?.trees.removeValue(forKey: id) }?.resume(throwing: HubError("The phone did not send its screen elements."))
            }
        }
        if let error = tree.error { throw HubError(error) }
        return tree.items
    }
}
