import CoreGraphics

/// Screen sizes in points (portrait) per model, so the Mac window has the device's real shape even before the Agent
/// Bridge or a screen picture is there, and never takes its shape from the camera picture.
///
/// iPads can run with Display Zoom "More Space", which changes the point size (an iPad Pro 11" M4 reports
/// 970 x 1408 instead of 834 x 1210) but not the shape. So the window takes its SHAPE from this table and its SIZE from
/// what the device reports when that has the same shape.
public enum DeviceScreens {
    public static let table: [String: CGSize] = [
        // iPhone 17 series (Air: 420 x 912)
        "iPhone18,1": CGSize(width: 402, height: 874), "iPhone18,2": CGSize(width: 440, height: 956),
        "iPhone18,3": CGSize(width: 402, height: 874), "iPhone18,4": CGSize(width: 420, height: 912),
        // iPhone 16 series
        "iPhone17,1": CGSize(width: 402, height: 874), "iPhone17,2": CGSize(width: 440, height: 956),
        "iPhone17,3": CGSize(width: 393, height: 852), "iPhone17,4": CGSize(width: 430, height: 932),
        "iPhone17,5": CGSize(width: 390, height: 844),
        // iPhone 15 series
        "iPhone16,1": CGSize(width: 393, height: 852), "iPhone16,2": CGSize(width: 430, height: 932),
        "iPhone15,4": CGSize(width: 393, height: 852), "iPhone15,5": CGSize(width: 430, height: 932),
        // iPhone 14 series
        "iPhone15,2": CGSize(width: 393, height: 852), "iPhone15,3": CGSize(width: 430, height: 932),
        "iPhone14,7": CGSize(width: 390, height: 844), "iPhone14,8": CGSize(width: 428, height: 926),
        // iPhone 13 series
        "iPhone14,2": CGSize(width: 390, height: 844), "iPhone14,3": CGSize(width: 428, height: 926),
        "iPhone14,4": CGSize(width: 375, height: 812), "iPhone14,5": CGSize(width: 390, height: 844),
        // iPhone SE (2nd, 3rd)
        "iPhone12,8": CGSize(width: 375, height: 667), "iPhone14,6": CGSize(width: 375, height: 667),
        // iPad Pro M4 11" and 13", iPad Pro M5
        "iPad16,3": CGSize(width: 834, height: 1210), "iPad16,4": CGSize(width: 834, height: 1210),
        "iPad16,5": CGSize(width: 1032, height: 1376), "iPad16,6": CGSize(width: 1032, height: 1376),
        "iPad17,1": CGSize(width: 834, height: 1210), "iPad17,2": CGSize(width: 834, height: 1210),
        "iPad17,3": CGSize(width: 1032, height: 1376), "iPad17,4": CGSize(width: 1032, height: 1376),
        // iPad Air M2 and M3 11" and 13"
        "iPad14,8": CGSize(width: 820, height: 1180), "iPad14,9": CGSize(width: 820, height: 1180),
        "iPad14,10": CGSize(width: 1024, height: 1366), "iPad14,11": CGSize(width: 1024, height: 1366),
        "iPad15,3": CGSize(width: 820, height: 1180), "iPad15,4": CGSize(width: 820, height: 1180),
        "iPad15,5": CGSize(width: 1024, height: 1366), "iPad15,6": CGSize(width: 1024, height: 1366),
        // iPad 10th gen, iPad (A16)
        "iPad13,18": CGSize(width: 820, height: 1180), "iPad13,19": CGSize(width: 820, height: 1180),
        "iPad15,7": CGSize(width: 820, height: 1180), "iPad15,8": CGSize(width: 820, height: 1180),
        // iPad mini 6, iPad mini (A17 Pro)
        "iPad14,1": CGSize(width: 744, height: 1133), "iPad14,2": CGSize(width: 744, height: 1133),
        "iPad16,1": CGSize(width: 744, height: 1133), "iPad16,2": CGSize(width: 744, height: 1133),
    ]

    /// Portrait screen size in points at the standard Display Zoom, if known.
    public static func portraitPoints(model: String) -> CGSize? { table[model] }

    /// Native panel resolution in pixels (portrait): standard points x scale (3 on iPhone, 2 on iPhone SE and iPad).
    /// iPad16,3: 1668 x 2420. iPhone17,3: 1179 x 2556.
    public static func nativePixels(model: String) -> CGSize? {
        guard let p = table[model] else { return nil }
        let scale: CGFloat = model.hasPrefix("iPhone") && !["iPhone12,8", "iPhone14,6"].contains(model) ? 3 : 2
        return CGSize(width: p.width * scale, height: p.height * scale)
    }

    public struct WindowScreen: Equatable, Sendable {
        /// Screen size in points, current orientation.
        public var points: CGSize
        /// The reported shape does not match the model's panel (worth a log line).
        public var shapeMismatch: Bool
        /// Where the size came from.
        public var source: Source
        public enum Source: Sendable, Equatable { case reported, table }
    }

    /// The device's screen in points for the window, in its current orientation.
    /// - `reported`: what the device reports (deviceInfo points, else the Agent Bridge's window size). It wins: Display
    ///   Zoom ("More Space", zoomed iPhones) changes the point size but not the shape.
    /// - The model table is the fallback, and the check: the reported shape should match the native pixel shape.
    /// - `landscape`: the current orientation when known; else the reported size's own orientation; else portrait.
    /// Never pass a camera picture size here.
    public static func windowScreen(model: String, reported: CGSize?, landscape: Bool?) -> WindowScreen? {
        let native = nativePixels(model: model)
        var portrait: CGSize
        var source = WindowScreen.Source.reported
        var mismatch = false
        if let reported, reported.width > 0, reported.height > 0 {
            portrait = CGSize(width: min(reported.width, reported.height), height: max(reported.width, reported.height))
            if let native { mismatch = abs(portrait.width / portrait.height - native.width / native.height) > 0.02 }
        } else if let known = portraitPoints(model: model) {
            portrait = known
            source = .table
        } else {
            return nil
        }
        let isLandscape = landscape ?? reported.map { $0.width > $0.height } ?? false
        let points = isLandscape ? CGSize(width: portrait.height, height: portrait.width) : portrait
        return WindowScreen(points: points, shapeMismatch: mismatch, source: source)
    }

    /// Window content size for a screen size, zoom, bezel and strip: exactly screen x zoom plus the frame.
    public static func windowContentSize(screen: CGSize, zoom: CGFloat, bezel: CGFloat, strip: CGFloat) -> CGSize {
        CGSize(width: (screen.width * zoom + 2 * bezel).rounded(), height: (screen.height * zoom + 2 * bezel + strip).rounded())
    }
}
