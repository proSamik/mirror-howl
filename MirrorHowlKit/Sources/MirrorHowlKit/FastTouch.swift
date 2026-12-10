import Foundation

/// Fast touch through iOS 27's CoreDevice HID services ("com.apple.coredevice.hid.indigo"): about 30 ms per tap.
/// Positions are 0...1 in the panel's NATIVE portrait orientation.
public protocol TouchInjector: Sendable {
    /// For logs and tool replies, e.g. "fast touch (CoreDevice)".
    var injectorName: String { get }
    func isReady() async -> Bool
    func tap(nx: Double, ny: Double, hold: Double) async throws
    /// One finger along a path: (x, y, milliseconds since start), native 0...1. `edge` marks an edge swipe.
    func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws
    func button(_ name: HIDButton, hold: Double) async throws
    /// Key presses on the keyboard usage page, in order.
    func keys(_ strokes: [KeyStroke]) async throws
    /// A platform action the injector does itself (Android's home, back, recents...). False: not supported here.
    func globalAction(_ action: String) async throws -> Bool
    /// Text typed by the platform (Android's inputText). False: type it as key presses.
    func inputText(_ text: String, submit: Bool) async throws -> Bool
    /// The real elements on screen (Android's accessibility tree). Nil: read the screen with text recognition.
    func accessibilityItems() async throws -> [ScreenTextItem]?
}

/// CoreDevice (iPhone and iPad) has none of these: gestures, key presses and text recognition do the work.
extension TouchInjector {
    public func globalAction(_ action: String) async throws -> Bool { false }
    public func inputText(_ text: String, submit: Bool) async throws -> Bool { false }
    public func accessibilityItems() async throws -> [ScreenTextItem]? { nil }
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

    /// A point in device points (in the current interface orientation) to the native portrait 0...1 space.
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
