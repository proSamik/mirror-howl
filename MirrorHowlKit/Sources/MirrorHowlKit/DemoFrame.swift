import CoreGraphics
import Foundation

/// What a Demo recording draws around the screen: the same shapes as the mirror window (DeviceFrame, the Android
/// cutout the phone reports), in device points for the screen as it is shown now (upright).
public struct DemoDeviceLook: Sendable, Equatable {
    public enum CutoutStyle: Sendable, Equatable {
        /// iPhone Dynamic Island or notch: fully rounded.
        case capsule
        /// Android notch or punch hole: rounded at the bottom, slightly at the top.
        case android
    }

    public struct Cutout: Sendable, Equatable {
        /// In fractions 0...1 of the upright screen, top left origin.
        public var rect: CGRect
        public var style: CutoutStyle
        public init(rect: CGRect, style: CutoutStyle) { self.rect = rect; self.style = style }
    }

    public var family: DeviceFamily
    /// Screen size in points as shown now (landscape when the device is turned).
    public var screenPoints: CGSize
    /// Screen corner radius in points.
    public var cornerRadius: Double
    /// Rim width in points (as the window: iPad 14, others 8).
    public var bezel: Double
    public var cutouts: [Cutout]
    /// iPad front camera in the rim, as a fraction of the upright screen (on its edge).
    public var cameraDot: CGPoint?

    public init(family: DeviceFamily, screenPoints: CGSize, cornerRadius: Double, bezel: Double, cutouts: [Cutout] = [],
                cameraDot: CGPoint? = nil) {
        self.family = family
        self.screenPoints = screenPoints
        self.cornerRadius = cornerRadius
        self.bezel = bezel
        self.cutouts = cutouts
        self.cameraDot = cameraDot
    }

    /// The window's rim width for a family.
    public static func bezel(for family: DeviceFamily) -> Double { family == .ipad ? 14 : 8 }

    /// The look of a device from its info, for the interface orientation shown now (iPhone cutout, iPad camera) and the
    /// picture's orientation (Android cutout rects turn with the picture).
    public static func from(info: DeviceInfo, uprightPoints: CGSize, interface: InterfaceOrientation) -> DemoDeviceLook {
        let family = info.family
        let radius = info.cornerRadii?.first ?? info.displayCornerRadius
            ?? Double(DeviceFrame.cornerRadius(shortSide: min(uprightPoints.width, uprightPoints.height), family: family))
        var cutouts: [Cutout] = []
        if family == .android {
            cutouts = (info.cutout?.rects(turned: info.orientation) ?? []).map {
                Cutout(rect: CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h), style: .android)
            }
        } else if let r = DeviceFrame.cutoutRect(model: info.model, interface: interface) {
            cutouts = [Cutout(rect: r, style: .capsule)]
        }
        return DemoDeviceLook(family: family, screenPoints: uprightPoints, cornerRadius: radius, bezel: bezel(for: family),
                              cutouts: cutouts, cameraDot: DeviceFrame.cameraDot(model: info.model, interface: interface))
    }
}

/// Where everything goes on a Demo recording's canvas (pixels, top left origin).
public struct DemoLayout: Sendable, Equatable {
    public var canvas: CGSize
    /// Pixels per device point.
    public var scale: Double
    public var screen: CGRect
    /// The device's outer edge (screen plus rim).
    public var outer: CGRect
    public var innerRadius: Double
    public var outerRadius: Double

    /// Room around the device, as a fraction of the canvas's shorter side.
    public static let margin = 0.06

    /// Fits the device (screen plus rim) in the canvas with a margin, centred.
    public init(look: DemoDeviceLook, canvas: CGSize) {
        self.canvas = canvas
        let outerPoints = CGSize(width: look.screenPoints.width + 2 * look.bezel, height: look.screenPoints.height + 2 * look.bezel)
        let pad = min(canvas.width, canvas.height) * Self.margin
        let room = CGSize(width: max(1, canvas.width - 2 * pad), height: max(1, canvas.height - 2 * pad))
        let s = min(room.width / max(1, outerPoints.width), room.height / max(1, outerPoints.height))
        scale = s
        let size = CGSize(width: outerPoints.width * s, height: outerPoints.height * s)
        outer = CGRect(x: (canvas.width - size.width) / 2, y: (canvas.height - size.height) / 2, width: size.width, height: size.height)
        screen = outer.insetBy(dx: look.bezel * s, dy: look.bezel * s)
        innerRadius = look.cornerRadius * s
        outerRadius = (look.cornerRadius + look.bezel) * s
    }

    /// The canvas for a recording: the device at its screen's pixel density (`pixelsPerPoint`) with the margin, no
    /// more than `maxLongEdge` on its long side, even sizes (the encoders want them).
    public static func canvas(for look: DemoDeviceLook, pixelsPerPoint: Double, maxLongEdge: Double = 2560) -> CGSize {
        let outer = CGSize(width: (look.screenPoints.width + 2 * look.bezel) * pixelsPerPoint,
                           height: (look.screenPoints.height + 2 * look.bezel) * pixelsPerPoint)
        let k = 1 / (1 - 2 * margin)
        var w = outer.width * k, h = outer.height * k
        let long = max(w, h)
        if long > maxLongEdge { w *= maxLongEdge / long; h *= maxLongEdge / long }
        func even(_ v: Double) -> Double { max(16, (v / 2).rounded() * 2) }
        return CGSize(width: even(w), height: even(h))
    }

    /// A point of the upright screen in device points to the canvas.
    public func canvasPoint(points p: CGPoint, screenPoints: CGSize) -> CGPoint {
        CGPoint(x: screen.minX + p.x / max(1, screenPoints.width) * screen.width,
                y: screen.minY + p.y / max(1, screenPoints.height) * screen.height)
    }

    /// A fraction 0...1 of the upright screen to the canvas.
    public func canvasPoint(unit p: CGPoint) -> CGPoint {
        CGPoint(x: screen.minX + p.x * screen.width, y: screen.minY + p.y * screen.height)
    }
}

/// Touch marks for Demo recordings: a soft circle where the person clicked or an agent tapped, following a drag, then
/// fading out. Pure: times in microseconds, positions in device points of the upright screen.
public struct TouchMarks: Sendable {
    public struct Mark: Sendable, Equatable {
        public var point: CGPoint
        /// 0...1.
        public var alpha: Double
        /// 1 while held; grows a little as it fades.
        public var scale: Double
    }

    private struct Touch {
        var point: CGPoint
        var down: UInt64
        var up: UInt64?
    }

    /// How long a mark takes to fade after the finger lifts.
    public var fadeMicros: UInt64 = 450_000
    /// A tap shows at least this long before it fades, so a quick click is seen.
    public var minShowMicros: UInt64 = 150_000
    private var touches: [Int: Touch] = [:]
    private var nextId = 1_000_000

    public init() {}

    public mutating func down(id: Int, at p: CGPoint, micros: UInt64) {
        touches[id] = Touch(point: p, down: micros)
    }

    public mutating func move(id: Int, to p: CGPoint) {
        touches[id]?.point = p
    }

    public mutating func up(id: Int, at p: CGPoint?, micros: UInt64) {
        if let p { touches[id]?.point = p }
        touches[id]?.up = micros
    }

    /// A whole tap at once (an agent's tap).
    public mutating func tap(at p: CGPoint, micros: UInt64) {
        nextId += 1
        touches[nextId] = Touch(point: p, down: micros, up: micros)
    }

    /// An agent's swipe: the mark slides from `from` to `to` over `durationMicros`.
    public mutating func swipe(from: CGPoint, to: CGPoint, micros: UInt64, durationMicros: UInt64) {
        nextId += 1
        touches[nextId] = Touch(point: from, down: micros, up: micros + durationMicros)
        swipes[nextId] = (from, to)
    }

    private var swipes: [Int: (CGPoint, CGPoint)] = [:]

    /// Marks to draw at `micros`; forgets the ones that faded.
    public mutating func marks(at micros: UInt64) -> [Mark] {
        var out: [Mark] = []
        for (id, t) in touches.sorted(by: { $0.key < $1.key }) {
            var point = t.point
            if let (from, to) = swipes[id], let up = t.up, up > t.down {
                let k = min(1, max(0, Double(micros &- t.down) / Double(up - t.down)))
                point = CGPoint(x: from.x + (to.x - from.x) * k, y: from.y + (to.y - from.y) * k)
            }
            guard let up = t.up else { out.append(Mark(point: point, alpha: 1, scale: 1)); continue }
            let fadeStart = max(up, t.down + minShowMicros)
            if micros < fadeStart { out.append(Mark(point: point, alpha: 1, scale: 1)); continue }
            let k = Double(micros - fadeStart) / Double(fadeMicros)
            if k >= 1 { touches[id] = nil; swipes[id] = nil; continue }
            out.append(Mark(point: point, alpha: 1 - k, scale: 1 + 0.4 * k))
        }
        return out
    }

    /// Something is on screen or will be (the canvas must be drawn again).
    public var isActive: Bool { !touches.isEmpty }
}
