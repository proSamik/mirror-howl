import CoreGraphics

/// The look of the mirrored iPad: where its front camera sits, and its screen corner radius.
public enum DeviceFrame {
    /// Which edge of the iPad carries the front camera.
    public enum CameraEdge: Sendable, Equatable {
        /// On the long edge, centred: the top when held in landscape (iPad Pro M4, iPad Air M2 and later, iPad 10th gen and later).
        case longEdge
        /// On the short edge, centred: the top when held in portrait (older iPads, iPad mini).
        case shortEdge
    }

    /// Camera edge for a model identifier such as "iPad16,3". Nil when unknown: draw no dot.
    public static func cameraEdge(model: String) -> CameraEdge? {
        guard model.hasPrefix("iPad"), let (major, minor) = parse(model) else { return nil }
        switch (major, minor) {
        case (13, 18), (13, 19): return .longEdge // iPad 10th generation
        case (14, 8...11): return .longEdge // iPad Air 11" and 13" (M2)
        case (15, 3...8): return .longEdge // iPad Air (M3), iPad (A16)
        case (16, 3...6): return .longEdge // iPad Pro 11" and 13" (M4)
        case (17, _): return .longEdge // iPad Pro (M5)
        case (14, 1...2), (16, 1...2): return .shortEdge // iPad mini 6, iPad mini (A17 Pro)
        case (6...14, _): return .shortEdge // older iPads, iPad Pro 2018 to 2022, iPad Air 3 to 5
        default: return nil
        }
    }

    static func parse(_ model: String) -> (Int, Int)? {
        let digits = model.dropFirst("iPad".count).split(separator: ",")
        guard digits.count == 2, let a = Int(digits[0]), let b = Int(digits[1]) else { return nil }
        return (a, b)
    }

    /// Camera position in the iPad's native portrait frame (0...1 on each axis, origin top left, as ReplayKit's buffers).
    /// Short edge: top centre. Long edge: centre of the right side in native portrait (the top when the iPad is turned
    /// so that this edge is up). Not yet checked against a real iPad picture for the long-edge side.
    public static func nativeCameraPoint(_ edge: CameraEdge) -> CGPoint {
        switch edge {
        case .shortEdge: return CGPoint(x: 0.5, y: 0)
        case .longEdge: return CGPoint(x: 1, y: 0.5)
        }
    }

    /// Where a native-portrait point appears in the upright picture, for the stream's orientation
    /// (the same rotation the mirror applies to the picture).
    public static func uprightPoint(_ p: CGPoint, orientation: DeviceOrientation) -> CGPoint {
        switch orientation {
        case .up: return p
        case .down: return CGPoint(x: 1 - p.x, y: 1 - p.y)
        case .right: return CGPoint(x: 1 - p.y, y: p.x) // picture turned 90 degrees clockwise
        case .left: return CGPoint(x: p.y, y: 1 - p.x) // picture turned 90 degrees counter-clockwise
        }
    }

    /// Camera dot position in the upright picture, or nil for unknown models.
    public static func cameraDot(model: String, orientation: DeviceOrientation) -> CGPoint? {
        cameraEdge(model: model).map { uprightPoint(nativeCameraPoint($0), orientation: orientation) }
    }

    /// Screen corner radius for a picture whose shorter side is `shortSide` (any unit).
    /// iPad: about 18 pt on a 970 pt side. iPhone: about 55 pt on a 393 pt side.
    public static func cornerRadius(shortSide: CGFloat, family: DeviceFamily = .ipad) -> CGFloat {
        switch family {
        case .ipad: return max(6, shortSide * 0.0186)
        case .iphone: return max(8, shortSide * 0.14)
        case .android: return max(8, shortSide * 0.08) // phones vary; a gentle rounding
        }
    }

    // MARK: Positions from the interface orientation

    /// Where a point of the device's native portrait frame appears on screen for an interface orientation (from
    /// SpringBoard). The broadcast buffer's orientation cannot be used: on iPadOS 27 the buffer arrives already
    /// rotated, marked "up".
    /// landscapeRight: the device is turned counter-clockwise, so its right edge is at the top.
    public static func interfacePoint(_ p: CGPoint, _ o: InterfaceOrientation) -> CGPoint {
        switch o {
        case .portrait: return p
        case .portraitUpsideDown: return CGPoint(x: 1 - p.x, y: 1 - p.y)
        case .landscapeRight: return CGPoint(x: p.y, y: 1 - p.x)
        case .landscapeLeft: return CGPoint(x: 1 - p.y, y: p.x)
        }
    }

    public static func interfaceRect(_ r: CGRect, _ o: InterfaceOrientation) -> CGRect {
        let a = interfacePoint(CGPoint(x: r.minX, y: r.minY), o), b = interfacePoint(CGPoint(x: r.maxX, y: r.maxY), o)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// How to turn the broadcast picture so it is upright on the Mac.
    /// On iPadOS 27, iPads with the camera on the long edge (iPad Pro M4 and later) get ReplayKit's orientation half a
    /// turn wrong in portrait: held upright, the picture arrives either already rotated and marked "up", or raw and
    /// marked "left", and both show upside down (measured on an iPad Pro 11-inch M4). Landscape with the camera at the
    /// top is right. So in portrait the mark is turned half a turn. Other devices are used as sent.
    public static func pictureOrientation(tagged: DeviceOrientation, interface: InterfaceOrientation?,
                                          model: String) -> DeviceOrientation {
        guard let interface, cameraEdge(model: model) == .longEdge else { return tagged }
        switch interface {
        case .portrait, .portraitUpsideDown: return tagged.halfTurned
        case .landscapeLeft, .landscapeRight: return tagged
        }
    }

    /// The front camera's position on screen (0...1), or nil for unknown models and for iPhones (they draw a cutout).
    /// Long-edge iPads (iPad Pro M4): top centre in "LANDSCAPE", bottom centre the other way, a side in portrait.
    public static func cameraDot(model: String, interface o: InterfaceOrientation) -> CGPoint? {
        cameraEdge(model: model).map { interfacePoint(nativeCameraPoint($0), o) }
    }

    /// The iPhone cutout's rectangle on screen (0...1) for an interface orientation, or nil.
    public static func cutoutRect(model: String, interface o: InterfaceOrientation) -> CGRect? {
        cutout(model: model).map { interfaceRect(nativeCutoutRect($0), o) }
    }

    /// How far content laid over the screen (a banner) keeps from the iPhone's cutout, as fractions of the screen:
    /// the cutout's far edge on the side it sits against (top in portrait, a side in landscape), zero elsewhere.
    public static func cutoutClearance(model: String, interface o: InterfaceOrientation) -> (top: CGFloat, leading: CGFloat, bottom: CGFloat, trailing: CGFloat) {
        guard let r = cutoutRect(model: model, interface: o) else { return (0, 0, 0, 0) }
        return (top: r.minY < 0.1 && r.maxY < 0.5 ? r.maxY : 0,
                leading: r.minX < 0.1 && r.maxX < 0.5 ? r.maxX : 0,
                bottom: r.maxY > 0.9 && r.minY > 0.5 ? 1 - r.minY : 0,
                trailing: r.maxX > 0.9 && r.minX > 0.5 ? 1 - r.minX : 0)
    }

    // MARK: iPhone cutouts

    /// What sits at the top of an iPhone screen.
    public enum Cutout: Sendable, Equatable {
        case dynamicIsland
        case notch
    }

    /// Cutout for an iPhone model identifier. Nil for iPads, iPhones without one (SE, 8 and older) and unknown models.
    public static func cutout(model: String) -> Cutout? {
        guard model.hasPrefix("iPhone") else { return nil }
        let digits = model.dropFirst("iPhone".count).split(separator: ",")
        guard digits.count == 2, let major = Int(digits[0]), let minor = Int(digits[1]) else { return nil }
        switch (major, minor) {
        case (17, 5): return .notch // iPhone 16e
        case (15, 2), (15, 3): return .dynamicIsland // iPhone 14 Pro, 14 Pro Max
        case (15, 4), (15, 5): return .dynamicIsland // iPhone 15, 15 Plus
        case (16, _), (17, _), (18, _): return .dynamicIsland // iPhone 15 Pro and later, 16, 17
        case (10, 3), (10, 6): return .notch // iPhone X
        case (11, 2), (11, 4), (11, 6), (11, 8): return .notch // XS, XS Max, XR
        case (12, 1), (12, 3), (12, 5): return .notch // iPhone 11 series
        case (13, _): return .notch // iPhone 12 series
        case (14, 2...5), (14, 7), (14, 8): return .notch // iPhone 13 series, 14, 14 Plus
        default: return nil // SE and older
        }
    }

    /// Cutout rectangle in the iPhone's native portrait frame, normalized (0...1), at the top centre.
    /// Dynamic Island: about 126 x 37 pt, 11 pt from the top on a 393 x 852 pt screen. Notch: about 209 x 30 pt on 375 x 812.
    public static func nativeCutoutRect(_ cutout: Cutout) -> CGRect {
        switch cutout {
        case .dynamicIsland: return CGRect(x: 0.5 - 0.16, y: 0.013, width: 0.32, height: 0.0435)
        case .notch: return CGRect(x: 0.5 - 0.279, y: 0, width: 0.558, height: 0.037)
        }
    }

    /// The cutout rectangle in the upright picture for the stream's orientation (it moves to a side in landscape).
    public static func uprightRect(_ r: CGRect, orientation: DeviceOrientation) -> CGRect {
        let a = uprightPoint(CGPoint(x: r.minX, y: r.minY), orientation: orientation)
        let b = uprightPoint(CGPoint(x: r.maxX, y: r.maxY), orientation: orientation)
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }
}
