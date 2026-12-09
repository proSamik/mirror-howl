import CoreGraphics
import CoreText
import CoreVideo
import Foundation

/// Shared facts and pure logic for the Mac camera extension ("Device Mirroring Camera") and the Mac app that feeds it.
public enum VirtualCamera {
    /// Name apps show in their camera list.
    public static let deviceName = "Device Mirroring Camera"
    public static let sourceStreamName = "Device Mirroring Camera"
    public static let sinkStreamName = "Device Mirroring Camera Input"
    /// Stable ids so apps remember the camera between launches.
    public static let deviceID = UUID(uuidString: "6F1C9D2E-3A4B-4C5D-8E7F-0A1B2C3D4E5F")!
    public static let sourceStreamID = UUID(uuidString: "6F1C9D2E-3A4B-4C5D-8E7F-0A1B2C3D4E60")!
    public static let sinkStreamID = UUID(uuidString: "6F1C9D2E-3A4B-4C5D-8E7F-0A1B2C3D4E61")!
    /// Custom device property (four-char code) the extension sets to "1" while any app reads the camera.
    public static let inUseSelector = "dmus"
    public static var inUseProperty: String { "4cc_\(inUseSelector)_glob_0000" }

    public static let standardSize = CGSize(width: 1280, height: 720)
    public static let fullHDSize = CGSize(width: 1920, height: 1080)
    public static let frameRate: Int32 = 30
    /// Frames older than this are replaced by the placeholder (never show a frozen picture).
    public static let staleAfter: TimeInterval = 0.5
    /// How long the device camera stays on after the last app stops using the Mac camera.
    public static let idleStopDelay: TimeInterval = 10

    /// Output size: 1280 x 720, or 1920 x 1080 when allowed and the input is at least that large.
    public static func outputSize(input: CGSize, allow1080: Bool) -> CGSize {
        if allow1080, max(input.width, input.height) >= 1920, min(input.width, input.height) >= 1080 { return fullHDSize }
        return standardSize
    }

    /// Where the picture goes inside the output: fitted and centred (a portrait iPhone picture gets side bars).
    public static func letterboxRect(input: CGSize, output: CGSize) -> CGRect {
        guard input.width > 0, input.height > 0, output.width > 0, output.height > 0 else { return .zero }
        let s = min(output.width / input.width, output.height / input.height)
        let w = (input.width * s).rounded(), h = (input.height * s).rounded()
        return CGRect(x: ((output.width - w) / 2).rounded(), y: ((output.height - h) / 2).rounded(), width: w, height: h)
    }

    /// Who sees the picture.
    public enum Target: Sendable { case webcam, macPreview }

    /// The webcam is never mirrored (video apps mirror their own self view). The Mac preview of the front camera is,
    /// like a selfie view. The device always sends the camera unmirrored.
    public static func shouldMirror(_ target: Target, position: CameraPosition) -> Bool {
        target == .macPreview && position == .front
    }

    /// Whether the device camera should run for the webcam, given whether an app uses it, whether the device camera is
    /// on, whether the Mac turned it on, and how long nobody has used it.
    public enum CameraDemand: Equatable, Sendable { case start, stop, keep }

    public static func demand(inUse: Bool, cameraOn: Bool, startedByMac: Bool, idleFor: TimeInterval) -> CameraDemand {
        if inUse { return cameraOn ? .keep : .start }
        if cameraOn, startedByMac, idleFor >= idleStopDelay { return .stop }
        return .keep
    }
}

/// The frame the camera shows when no picture comes in: dark, a camera glyph and one line of text.
public enum PlaceholderFrame {
    public static let message = "Turn on the camera in Device Mirroring"

    /// A 32BGRA pixel buffer, IOSurface backed.
    public static func render(width: Int, height: Int, message: String = message) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any], kCVPixelBufferCGBitmapContextCompatibilityKey: true]
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess, let buffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        let w = CGFloat(width), h = CGFloat(height), unit = h / 720

        // Background: a dark vertical gradient.
        let colors = [CGColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1), CGColor(red: 0.02, green: 0.02, blue: 0.03, alpha: 1)] as CFArray
        if let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors, locations: [0, 1]) {
            ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: h), end: CGPoint(x: 0, y: 0), options: [])
        }

        // Camera glyph: a rounded body and a lens triangle, centred above the text.
        let glyph = CGColor(red: 0.55, green: 0.58, blue: 0.65, alpha: 1)
        ctx.setFillColor(glyph)
        let bodyW = 120 * unit, bodyH = 80 * unit
        let body = CGRect(x: w / 2 - bodyW / 2 - 20 * unit, y: h / 2 + 10 * unit, width: bodyW, height: bodyH)
        ctx.addPath(CGPath(roundedRect: body, cornerWidth: 16 * unit, cornerHeight: 16 * unit, transform: nil))
        ctx.fillPath()
        ctx.move(to: CGPoint(x: body.maxX + 8 * unit, y: body.midY))
        ctx.addLine(to: CGPoint(x: body.maxX + 48 * unit, y: body.maxY - 4 * unit))
        ctx.addLine(to: CGPoint(x: body.maxX + 48 * unit, y: body.minY + 4 * unit))
        ctx.closePath()
        ctx.fillPath()

        // Text, centred.
        let font = CTFontCreateWithName("Helvetica Neue" as CFString, 34 * unit, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0.85, green: 0.87, blue: 0.9, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: message, attributes: attributes))
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        ctx.textPosition = CGPoint(x: (w - bounds.width) / 2 - bounds.minX, y: h / 2 - 60 * unit)
        CTLineDraw(line, ctx)
        return buffer
    }
}
