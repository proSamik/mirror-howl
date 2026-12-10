import Foundation

/// A Sendable point (CGPoint is fine too; this keeps the API free of CoreGraphics).
public struct CGPointValue: Sendable, Equatable {
    public var x: Double, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

/// Which camera.
public enum CameraLens: String, Codable, Sendable, CaseIterable {
    case front, backWide, backUltraWide, backTelephoto

    public var title: String {
        switch self {
        case .front: return "Front"
        case .backWide: return "Back Wide"
        case .backUltraWide: return "Back Ultra Wide"
        case .backTelephoto: return "Back Telephoto"
        }
    }

    public var position: CameraPosition { self == .front ? .front : .back }
}

public enum CameraResolution: String, Codable, Sendable, CaseIterable, Comparable {
    case hd720 = "720p", hd1080 = "1080p", uhd4K = "4K"

    /// Long edge in pixels.
    public var longEdge: Int {
        switch self {
        case .hd720: return 1280
        case .hd1080: return 1920
        case .uhd4K: return 3840
        }
    }

    /// H.264 bit rate that keeps this resolution sharp on a local network.
    public func bitRate(frameRate: Int) -> Int {
        let base: Int
        switch self {
        case .hd720: base = 4_000_000
        case .hd1080: base = 8_000_000
        case .uhd4K: base = 20_000_000
        }
        return frameRate > 30 ? base * 3 / 2 : base
    }

    public static func < (a: Self, b: Self) -> Bool { a.longEdge < b.longEdge }
}

/// What the active camera can do, reported by the device after every change. Only fields that apply are set,
/// so the Mac shows only the controls that work.
public struct CameraCapabilities: Codable, Sendable, Equatable {
    public var on: Bool
    public var lenses: [CameraLens]
    public var lens: CameraLens

    public var minZoom: Double
    public var maxZoom: Double
    public var zoom: Double
    /// Zoom factors where a multi-lens camera switches lenses (from virtualDeviceSwitchOverVideoZoomFactors).
    public var zoomSwitchOvers: [Double]

    public var cinematicSupported: Bool
    public var cinematic: Bool
    /// f-number range for the simulated aperture (background blur), when Cinematic Video is on.
    public var minAperture: Double?
    public var maxAperture: Double?
    public var aperture: Double?

    public var centerStageSupported: Bool
    public var centerStage: Bool

    /// Video Effects the user turns on in iOS (apps can only read them).
    public var portraitEffectActive: Bool
    public var studioLightActive: Bool
    public var reactionsEnabled: Bool
    public var backgroundReplacementActive: Bool

    public var focusPointSupported: Bool
    public var exposurePointSupported: Bool
    public var minExposureBias: Double
    public var maxExposureBias: Double
    public var exposureBias: Double
    public var focusExposureLocked: Bool
    public var whiteBalanceLocked: Bool

    public var torchSupported: Bool
    /// 0 is off.
    public var torchLevel: Double

    public var resolutions: [CameraResolution]
    public var resolution: CameraResolution
    public var frameRates: [Int]
    public var frameRate: Int
    public var hdrSupported: Bool
    public var hdr: Bool
    public var stabilizationModes: [String]
    public var stabilization: String

    // Pro: each set only when the camera supports it.
    /// "auto", "locked" or "manual".
    public var exposureMode: String = "auto"
    public var manualExposureSupported = false
    public var minISO: Double = 0, maxISO: Double = 0, iso: Double = 0
    /// Shutter in seconds.
    public var minShutter: Double = 0, maxShutter: Double = 0, shutter: Double = 0
    /// How far the current exposure is from the metered one, in EV (live readout).
    public var exposureOffset: Double = 0
    /// "auto" or "manual".
    public var focusMode: String = "auto"
    public var manualFocusSupported = false
    /// 0 (near) to 1 (far).
    public var lensPosition: Double = 0
    /// "auto", "locked" or "manual".
    public var whiteBalanceMode: String = "auto"
    public var manualWhiteBalanceSupported = false
    public var temperature: Double = 0, tint: Double = 0
    /// "sRGB", "P3", "HLG", "appleLog": what the active format offers.
    public var colorSpaces: [String] = []
    public var colorSpace: String = "sRGB"

    /// Set when the last change failed (plain words).
    public var error: String?

    public init(on: Bool = false, lenses: [CameraLens] = [], lens: CameraLens = .front, minZoom: Double = 1, maxZoom: Double = 1, zoom: Double = 1,
                zoomSwitchOvers: [Double] = [], cinematicSupported: Bool = false, cinematic: Bool = false, minAperture: Double? = nil,
                maxAperture: Double? = nil, aperture: Double? = nil, centerStageSupported: Bool = false, centerStage: Bool = false,
                portraitEffectActive: Bool = false, studioLightActive: Bool = false, reactionsEnabled: Bool = false,
                backgroundReplacementActive: Bool = false, focusPointSupported: Bool = false, exposurePointSupported: Bool = false,
                minExposureBias: Double = 0, maxExposureBias: Double = 0, exposureBias: Double = 0, focusExposureLocked: Bool = false,
                whiteBalanceLocked: Bool = false, torchSupported: Bool = false, torchLevel: Double = 0, resolutions: [CameraResolution] = [.hd720],
                resolution: CameraResolution = .hd720, frameRates: [Int] = [30], frameRate: Int = 30, hdrSupported: Bool = false, hdr: Bool = false,
                stabilizationModes: [String] = [], stabilization: String = "off", error: String? = nil) {
        self.on = on; self.lenses = lenses; self.lens = lens
        self.minZoom = minZoom; self.maxZoom = maxZoom; self.zoom = zoom; self.zoomSwitchOvers = zoomSwitchOvers
        self.cinematicSupported = cinematicSupported; self.cinematic = cinematic
        self.minAperture = minAperture; self.maxAperture = maxAperture; self.aperture = aperture
        self.centerStageSupported = centerStageSupported; self.centerStage = centerStage
        self.portraitEffectActive = portraitEffectActive; self.studioLightActive = studioLightActive
        self.reactionsEnabled = reactionsEnabled; self.backgroundReplacementActive = backgroundReplacementActive
        self.focusPointSupported = focusPointSupported; self.exposurePointSupported = exposurePointSupported
        self.minExposureBias = minExposureBias; self.maxExposureBias = maxExposureBias; self.exposureBias = exposureBias
        self.focusExposureLocked = focusExposureLocked; self.whiteBalanceLocked = whiteBalanceLocked
        self.torchSupported = torchSupported; self.torchLevel = torchLevel
        self.resolutions = resolutions; self.resolution = resolution; self.frameRates = frameRates; self.frameRate = frameRate
        self.hdrSupported = hdrSupported; self.hdr = hdr; self.stabilizationModes = stabilizationModes; self.stabilization = stabilization
        self.error = error
    }
}

/// A change to the camera. Every field is optional: only the ones set are applied.
public struct CameraSettings: Codable, Sendable, Equatable {
    public var lens: CameraLens?
    public var zoom: Double?
    /// Smooth zoom (ramp) instead of a jump.
    public var zoomRate: Double?
    public var cinematic: Bool?
    public var aperture: Double?
    public var centerStage: Bool?
    /// Normalized point in the picture (0...1, top left), unmirrored.
    public var focusPoint: PointValue?
    public var exposurePoint: PointValue?
    public var exposureBias: Double?
    public var lockFocusExposure: Bool?
    public var lockWhiteBalance: Bool?
    /// 0 turns the torch off.
    public var torchLevel: Double?
    public var resolution: CameraResolution?
    public var frameRate: Int?
    public var hdr: Bool?
    public var stabilization: String?
    /// Open iOS's Video Effects panel (Portrait, Studio Light, Reactions, Background) on the device.
    public var showVideoEffects: Bool?

    // Pro
    /// "auto" or "manual" (manual uses iso and shutter; missing ones keep their current value).
    public var exposureMode: String?
    public var iso: Double?
    /// Seconds, e.g. 1/120 = 0.00833.
    public var shutter: Double?
    /// "auto" or "manual" (manual uses lensPosition).
    public var focusMode: String?
    public var lensPosition: Double?
    /// "auto", "manual" (temperature and tint), a preset ("daylight", "cloudy", "tungsten", "fluorescent")
    /// or "grayWorld" (neutral from the whole picture, like a gray card).
    public var whiteBalance: String?
    public var temperature: Double?
    public var tint: Double?
    public var colorSpace: String?

    public init(lens: CameraLens? = nil, zoom: Double? = nil, zoomRate: Double? = nil, cinematic: Bool? = nil, aperture: Double? = nil,
                centerStage: Bool? = nil, focusPoint: PointValue? = nil, exposurePoint: PointValue? = nil, exposureBias: Double? = nil,
                lockFocusExposure: Bool? = nil, lockWhiteBalance: Bool? = nil, torchLevel: Double? = nil, resolution: CameraResolution? = nil,
                frameRate: Int? = nil, hdr: Bool? = nil, stabilization: String? = nil, showVideoEffects: Bool? = nil) {
        self.lens = lens; self.zoom = zoom; self.zoomRate = zoomRate; self.cinematic = cinematic; self.aperture = aperture
        self.centerStage = centerStage; self.focusPoint = focusPoint; self.exposurePoint = exposurePoint; self.exposureBias = exposureBias
        self.lockFocusExposure = lockFocusExposure; self.lockWhiteBalance = lockWhiteBalance; self.torchLevel = torchLevel
        self.resolution = resolution; self.frameRate = frameRate; self.hdr = hdr; self.stabilization = stabilization
        self.showVideoEffects = showVideoEffects
    }

    public struct PointValue: Codable, Sendable, Equatable {
        public var x: Double, y: Double
        public init(x: Double, y: Double) { self.x = x; self.y = y }
    }

    public var isEmpty: Bool { self == CameraSettings() }

    /// Keeps only what the active camera supports, clamping numbers into range. Returns the usable settings and a plain
    /// sentence for each part that was dropped.
    public func filtered(by c: CameraCapabilities) -> (settings: CameraSettings, dropped: [String]) {
        var s = CameraSettings()
        var dropped: [String] = []
        func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double { min(max(v, lo), hi) }

        if let lens { if c.lenses.contains(lens) { s.lens = lens } else { dropped.append("This device has no \(lens.title.lowercased()) camera.") } }
        // When the lens changes, the other values refer to the new camera: the device checks them after switching.
        let switching = s.lens != nil && s.lens != c.lens
        if let zoom { s.zoom = switching ? zoom : clamp(zoom, c.minZoom, c.maxZoom) }
        if let zoomRate { s.zoomRate = max(0.1, zoomRate) }
        if let cinematic {
            if !cinematic || c.cinematicSupported || switching { s.cinematic = cinematic } else { dropped.append("Cinematic video is not available on this camera.") }
        }
        if let aperture {
            if let lo = c.minAperture, let hi = c.maxAperture, (c.cinematic || s.cinematic == true) { s.aperture = clamp(aperture, lo, hi) }
            else if switching { s.aperture = aperture }
            else { dropped.append("Background blur needs Cinematic video on.") }
        }
        if let centerStage {
            if !centerStage || c.centerStageSupported || switching { s.centerStage = centerStage } else { dropped.append("Center Stage is not available on this camera.") }
        }
        if let p = focusPoint {
            if c.focusPointSupported || c.cinematic || switching { s.focusPoint = PointValue(x: clamp(p.x, 0, 1), y: clamp(p.y, 0, 1)) }
            else { dropped.append("This camera cannot focus on a point.") }
        }
        if let p = exposurePoint {
            if c.exposurePointSupported || switching { s.exposurePoint = PointValue(x: clamp(p.x, 0, 1), y: clamp(p.y, 0, 1)) }
            else { dropped.append("This camera cannot meter on a point.") }
        }
        if let exposureBias { s.exposureBias = switching ? exposureBias : clamp(exposureBias, c.minExposureBias, c.maxExposureBias) }
        if let lockFocusExposure { s.lockFocusExposure = lockFocusExposure }
        if let lockWhiteBalance { s.lockWhiteBalance = lockWhiteBalance }
        if let torchLevel {
            if torchLevel <= 0 || c.torchSupported || switching { s.torchLevel = clamp(torchLevel, 0, 1) } else { dropped.append("This camera has no light.") }
        }
        if let resolution {
            if c.resolutions.contains(resolution) || switching { s.resolution = resolution }
            else if let best = c.resolutions.filter({ $0 <= resolution }).max() { s.resolution = best; dropped.append("\(resolution.rawValue) is not available; using \(best.rawValue).") }
            else { dropped.append("\(resolution.rawValue) is not available.") }
        }
        if let frameRate {
            if c.frameRates.contains(frameRate) || switching { s.frameRate = frameRate } else { dropped.append("\(frameRate) fps is not available.") }
        }
        if let hdr { if !hdr || c.hdrSupported || switching { s.hdr = hdr } else { dropped.append("HDR video is not available on this camera.") } }
        if let stabilization {
            if c.stabilizationModes.contains(stabilization) || stabilization == "off" || switching { s.stabilization = stabilization }
            else { dropped.append("That stabilization mode is not available.") }
        }
        if let showVideoEffects { s.showVideoEffects = showVideoEffects }

        // Pro
        if let mode = exposureMode {
            if mode == "auto" || c.manualExposureSupported || switching { s.exposureMode = mode } else { dropped.append("Manual exposure is not available on this camera.") }
        }
        if let iso { s.iso = switching || c.maxISO == 0 ? iso : clamp(iso, c.minISO, c.maxISO); if s.exposureMode == nil, c.manualExposureSupported { s.exposureMode = "manual" } }
        if let shutter { s.shutter = switching || c.maxShutter == 0 ? shutter : clamp(shutter, c.minShutter, c.maxShutter); if s.exposureMode == nil, c.manualExposureSupported { s.exposureMode = "manual" } }
        if (s.iso != nil || s.shutter != nil), !c.manualExposureSupported, !switching { s.iso = nil; s.shutter = nil; dropped.append("Manual exposure is not available on this camera.") }
        if let mode = focusMode {
            if mode == "auto" || c.manualFocusSupported || switching { s.focusMode = mode } else { dropped.append("Manual focus is not available on this camera.") }
        }
        if let lensPosition {
            if c.manualFocusSupported || switching { s.lensPosition = clamp(lensPosition, 0, 1); if s.focusMode == nil { s.focusMode = "manual" } }
            else { dropped.append("Manual focus is not available on this camera.") }
        }
        if let wb = whiteBalance {
            let manual = wb != "auto"
            if !manual || c.manualWhiteBalanceSupported || switching { s.whiteBalance = wb } else { dropped.append("Manual white balance is not available on this camera.") }
        }
        if let temperature { if c.manualWhiteBalanceSupported || switching { s.temperature = clamp(temperature, 2000, 10000); if s.whiteBalance == nil { s.whiteBalance = "manual" } } }
        if let tint { if c.manualWhiteBalanceSupported || switching { s.tint = clamp(tint, -150, 150); if s.whiteBalance == nil { s.whiteBalance = "manual" } } }
        if let colorSpace {
            if c.colorSpaces.contains(colorSpace) || switching { s.colorSpace = colorSpace } else { dropped.append("\(colorSpace) is not available on this camera.") }
        }
        return (s, dropped)
    }
}

public enum CameraGeometry {
    /// A click in a view showing the camera picture (top-left origin) to the picture's own point (0...1), for
    /// "fit" (letterboxed) or "fill" (cropped) display, undoing a mirrored preview. Nil when outside the picture.
    public static func picturePoint(viewPoint p: CGPointValue, viewSize v: CGSizeValue, pictureSize pic: CGSizeValue,
                                    fill: Bool, mirrored: Bool) -> CameraSettings.PointValue? {
        guard v.width > 0, v.height > 0, pic.width > 0, pic.height > 0 else { return nil }
        let s = fill ? max(v.width / pic.width, v.height / pic.height) : min(v.width / pic.width, v.height / pic.height)
        let w = pic.width * s, h = pic.height * s
        var x = (p.x - (v.width - w) / 2) / w
        let y = (p.y - (v.height - h) / 2) / h
        guard (0...1).contains(x), (0...1).contains(y) else { return nil }
        if mirrored { x = 1 - x }
        return .init(x: x, y: y)
    }

    /// A point in the upright picture (0...1, top left) to the camera's point-of-interest space (landscape sensor,
    /// top left), given the capture connection's rotation angle (0, 90, 180, 270 degrees clockwise).
    public static func sensorPoint(fromPicture p: CameraSettings.PointValue, rotationAngle: Double) -> CameraSettings.PointValue {
        switch Int((rotationAngle.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360).rounded()) {
        case 90: return .init(x: p.y, y: 1 - p.x)
        case 180: return .init(x: 1 - p.x, y: 1 - p.y)
        case 270: return .init(x: 1 - p.y, y: p.x)
        default: return p
        }
    }
}

public enum WhiteBalancePreset {
    /// Kelvin for the named presets.
    public static let temperatures: [String: Double] = ["daylight": 5500, "cloudy": 6500, "tungsten": 3200, "fluorescent": 4000, "shade": 7500]
}

extension CameraSettings {
    /// A preset that recreates the current state (for "Save Preset").
    public static func preset(from c: CameraCapabilities) -> CameraSettings {
        var s = CameraSettings(lens: c.lens, zoom: c.zoom, cinematic: c.cinematicSupported ? c.cinematic : nil, aperture: c.cinematic ? c.aperture : nil,
                               centerStage: c.centerStageSupported ? c.centerStage : nil, exposureBias: c.exposureBias,
                               resolution: c.resolution, frameRate: c.frameRate, hdr: c.hdrSupported ? c.hdr : nil, stabilization: c.stabilization)
        if c.exposureMode == "manual" { s.exposureMode = "manual"; s.iso = c.iso; s.shutter = c.shutter }
        if c.focusMode == "manual" { s.focusMode = "manual"; s.lensPosition = c.lensPosition }
        if c.whiteBalanceMode == "manual" { s.whiteBalance = "manual"; s.temperature = c.temperature; s.tint = c.tint }
        if c.colorSpaces.count > 1 { s.colorSpace = c.colorSpace }
        return s
    }
}
