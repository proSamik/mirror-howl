import Foundation

/// Live touch: the device finger follows the Mac's mouse as it moves (like iPhone Mirroring), instead of replaying a
/// gesture after the mouse is released. Speed and lift-off velocity are the real ones, so paging scroll views flip, and
/// holding the mouse still holds the finger (a long press happens by itself).
public enum LiveTouchEvent: Sendable, Equatable {
    /// Device points (current orientation, top left origin).
    case down(x: Double, y: Double)
    case move(x: Double, y: Double)
    case up(x: Double, y: Double)
    case cancel
}

/// Mouse button to live touch events. Times in seconds. Pure, so it can be tested.
public struct MouseTouchTracker: Sendable {
    /// Moves closer than this (device points) to the press are not sent: a click with a shaky hand stays a tap.
    public var slop: Double = 4
    /// At most this many moves a second (the newest position is always sent, by `flush`).
    public var maxRate: Double = 120

    private var start: (x: Double, y: Double)?
    private var dragging = false
    private var lastSentAt: Double = 0
    private var lastSent: (x: Double, y: Double)?
    private var pending: (x: Double, y: Double)?

    public init() {}

    public var isDown: Bool { start != nil }
    /// A move is waiting for the rate limit; call `flush` after `nextFlushDelay`.
    public var hasPending: Bool { pending != nil }
    public var nextFlushDelay: Double { 1 / maxRate }

    public mutating func down(x: Double, y: Double, at t: Double) -> [LiveTouchEvent] {
        var out: [LiveTouchEvent] = []
        if start != nil { out.append(.cancel) } // a lost mouseUp
        start = (x, y)
        dragging = false
        pending = nil
        lastSent = (x, y)
        lastSentAt = t
        out.append(.down(x: x, y: y))
        return out
    }

    public mutating func drag(x: Double, y: Double, at t: Double) -> [LiveTouchEvent] {
        guard let s = start else { return [] }
        if !dragging {
            guard hypot(x - s.x, y - s.y) >= slop else { return [] }
            dragging = true
        }
        if t - lastSentAt >= 1 / maxRate {
            pending = nil
            return sendMove(x, y, t)
        }
        pending = (x, y)
        return []
    }

    /// Sends the move held back by the rate limit (the mouse stopped: the finger must reach the last position).
    public mutating func flush(at t: Double) -> [LiveTouchEvent] {
        guard start != nil, let p = pending else { return [] }
        pending = nil
        return sendMove(p.x, p.y, t)
    }

    public mutating func up(x: Double, y: Double, at t: Double) -> [LiveTouchEvent] {
        guard let s = start else { return [] }
        start = nil
        defer { pending = nil; lastSent = nil }
        // Barely moved: lift where it went down (no accidental micro-drag).
        guard dragging else { return [.up(x: s.x, y: s.y)] }
        var out: [LiveTouchEvent] = []
        if let p = pending, lastSent.map({ $0 != p }) ?? true { out.append(.move(x: p.x, y: p.y)) }
        out.append(.up(x: x, y: y))
        return out
    }

    public mutating func cancel() -> [LiveTouchEvent] {
        guard start != nil else { return [] }
        start = nil
        pending = nil
        return [.cancel]
    }

    private mutating func sendMove(_ x: Double, _ y: Double, _ t: Double) -> [LiveTouchEvent] {
        if let l = lastSent, l == (x, y) { return [] }
        lastSent = (x, y)
        lastSentAt = t
        return [.move(x: x, y: y)]
    }
}

/// Mac scrolling to a touch drag (fast touch has no HID scroll: the universal HID service needs a media session).
/// Trackpad: the finger goes down at the pointer when the two-finger scroll begins, follows the accumulated deltas,
/// and lifts when the fingers do; momentum events are ignored (the device makes its own from the lift-off speed), so a
/// flick pages a carousel. Mouse wheels (line deltas): about 40 points a line, lifted after a short pause.
public struct ScrollTouchSynth: Sendable {
    public enum Phase: Sendable, Equatable { case began, changed, ended, momentum, wheel }

    public var pointsPerLine: Double = 40
    /// Wheel gestures lift after this long without a wheel event.
    public var wheelIdle: Double = 0.12
    /// Device size in points, to keep the finger on the screen.
    public var bounds: (width: Double, height: Double)

    private var finger: (x: Double, y: Double)?
    private var wheelActive = false
    private var lastWheelAt: Double = 0

    public init(width: Double, height: Double) { bounds = (width, height) }

    public var isActive: Bool { finger != nil }

    /// `dx`, `dy`: how far the content should move, in device points (NSEvent scrollingDelta divided by the window
    /// zoom; positive dy moves the content down). The finger moves the same way as the content.
    public mutating func scroll(phase: Phase, dx: Double, dy: Double, pointerX: Double, pointerY: Double, at t: Double) -> [LiveTouchEvent] {
        switch phase {
        case .momentum:
            return [] // the device's own momentum comes from the lift-off velocity
        case .began:
            var out = end()
            let p = clamp(pointerX, pointerY)
            finger = p
            wheelActive = false
            out.append(.down(x: p.x, y: p.y))
            if dx != 0 || dy != 0 { out += moveBy(dx, dy) }
            return out
        case .changed:
            guard finger != nil else { return scroll(phase: .began, dx: dx, dy: dy, pointerX: pointerX, pointerY: pointerY, at: t) }
            return moveBy(dx, dy)
        case .ended:
            var out: [LiveTouchEvent] = []
            if dx != 0 || dy != 0 { out += moveBy(dx, dy) }
            return out + end()
        case .wheel:
            var out: [LiveTouchEvent] = []
            if finger == nil || !wheelActive {
                out += end()
                let p = clamp(pointerX, pointerY)
                finger = p
                wheelActive = true
                out.append(.down(x: p.x, y: p.y))
            }
            lastWheelAt = t
            return out + moveBy(dx * pointsPerLine, dy * pointsPerLine)
        }
    }

    /// Call every few ms: lifts a wheel gesture after `wheelIdle`.
    public mutating func tick(at t: Double) -> [LiveTouchEvent] {
        guard wheelActive, finger != nil, t - lastWheelAt >= wheelIdle else { return [] }
        return end()
    }

    public mutating func end() -> [LiveTouchEvent] {
        guard let f = finger else { return [] }
        finger = nil
        wheelActive = false
        return [.up(x: f.x, y: f.y)]
    }

    private mutating func moveBy(_ dx: Double, _ dy: Double) -> [LiveTouchEvent] {
        guard let f = finger, dx != 0 || dy != 0 else { return [] }
        let p = clamp(f.x + dx, f.y + dy)
        finger = p
        return [.move(x: p.x, y: p.y)]
    }

    private func clamp(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
        (min(max(x, 1), max(1, bounds.width - 1)), min(max(y, 1), max(1, bounds.height - 1)))
    }
}

/// Moves held back while fast touch is busy: only the newest position of a touch matters, the rest of the order stays.
public enum TouchQueue {
    public static func coalesce(_ events: [LiveTouchEvent]) -> [LiveTouchEvent] {
        var out: [LiveTouchEvent] = []
        for e in events {
            if case .move = e, let last = out.last, case .move = last { out[out.count - 1] = e } else { out.append(e) }
        }
        return out
    }
}

/// Live touch events as fast touch requests (the Mac app's CoreDeviceHID.stream), positions in the panel's native
/// 0...1 space.
public enum LiveTouchWire {
    public static func body(_ e: LiveTouchEvent, touch: Int, size: CGSizeValue, orientation: InterfaceOrientation) -> [String: JSONValue]? {
        func pos(_ x: Double, _ y: Double) -> (Double, Double) {
            let n = NativeTouch.normalized(x: x, y: y, size: size, orientation: orientation)
            return (n.x, n.y)
        }
        switch e {
        case .down(let x, let y):
            let (nx, ny) = pos(x, y)
            // From an edge (e.g. up from the bottom for Home): marked, as iOS needs it for system gestures.
            return ["op": "down", "touch": .int(touch), "x": .double(nx), "y": .double(ny), "edge": .int(NativeTouch.edge(nx: nx, ny: ny).rawValue)]
        case .move(let x, let y):
            let (nx, ny) = pos(x, y)
            return ["op": "move", "touch": .int(touch), "x": .double(nx), "y": .double(ny)]
        case .up(let x, let y):
            let (nx, ny) = pos(x, y)
            return ["op": "up", "touch": .int(touch), "x": .double(nx), "y": .double(ny)]
        case .cancel:
            return ["op": "cancel", "touch": .int(touch)]
        }
    }
}
