import CoreGraphics

/// Maps between the Mac mirror view and the iPad's screen.
///
/// The mirrored picture is drawn "aspect fit" inside the view (letterboxed). A point in the view becomes a
/// position in the picture (0...1 on each axis), then a point in the iPad's coordinate space, which is what
/// WebDriverAgent expects (points, origin top left, in the current orientation).
public struct CoordinateMapper: Sendable, Equatable {
    /// Size of the view the picture is drawn into (any unit, origin top left).
    public var viewSize: CGSize
    /// Size of the upright picture (after applying the orientation), in pixels or any unit with the right aspect.
    public var contentSize: CGSize
    /// Size of the iPad screen in points, in the current orientation (WebDriverAgent window size).
    public var deviceSize: CGSize

    public init(viewSize: CGSize, contentSize: CGSize, deviceSize: CGSize) {
        self.viewSize = viewSize
        self.contentSize = contentSize
        self.deviceSize = deviceSize
    }

    /// The rectangle inside the view where the picture is drawn.
    public var contentRect: CGRect {
        guard contentSize.width > 0, contentSize.height > 0, viewSize.width > 0, viewSize.height > 0 else { return .zero }
        let scale = min(viewSize.width / contentSize.width, viewSize.height / contentSize.height)
        let w = contentSize.width * scale, h = contentSize.height * scale
        return CGRect(x: (viewSize.width - w) / 2, y: (viewSize.height - h) / 2, width: w, height: h)
    }

    /// Position in the picture, 0...1 on each axis. Nil when the point is on the letterbox bars.
    public func normalized(fromView p: CGPoint) -> CGPoint? {
        let r = contentRect
        guard r.width > 0, r.height > 0 else { return nil }
        let x = (p.x - r.minX) / r.width, y = (p.y - r.minY) / r.height
        guard (0...1).contains(x), (0...1).contains(y) else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// iPad point for a view point, or nil when outside the picture.
    public func devicePoint(fromView p: CGPoint) -> CGPoint? {
        guard let n = normalized(fromView: p) else { return nil }
        return CGPoint(x: n.x * deviceSize.width, y: n.y * deviceSize.height)
    }

    /// iPad point for a view point, clamped to the picture (useful for drags that leave the picture).
    public func clampedDevicePoint(fromView p: CGPoint) -> CGPoint {
        let r = contentRect
        guard r.width > 0, r.height > 0 else { return .zero }
        let x = min(max((p.x - r.minX) / r.width, 0), 1), y = min(max((p.y - r.minY) / r.height, 0), 1)
        return CGPoint(x: x * deviceSize.width, y: y * deviceSize.height)
    }

    /// View point for an iPad point.
    public func viewPoint(fromDevice p: CGPoint) -> CGPoint {
        let r = contentRect
        guard deviceSize.width > 0, deviceSize.height > 0 else { return .zero }
        return CGPoint(x: r.minX + p.x / deviceSize.width * r.width, y: r.minY + p.y / deviceSize.height * r.height)
    }

    /// Upright size of a picture whose raw (sensor or buffer) size is `raw`.
    public static func uprightSize(raw: CGSize, orientation: DeviceOrientation) -> CGSize {
        orientation.isLandscape ? CGSize(width: raw.height, height: raw.width) : raw
    }

    /// Device size in points in the current orientation, from the portrait size.
    public static func orientedDeviceSize(portraitPoints: CGSize, orientation: DeviceOrientation) -> CGSize {
        orientation.isLandscape ? CGSize(width: portraitPoints.height, height: portraitPoints.width) : portraitPoints
    }
}
