import CoreImage
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Turns a decoded video frame into a PNG or JPEG, upright and optionally scaled down.
public final class FrameImageEncoder: @unchecked Sendable {
    private let context = CIContext(options: [.cacheIntermediates: false])

    public init() {}

    public enum Format: Sendable { case png, jpeg(quality: Double) }

    public func encode(_ pixelBuffer: CVPixelBuffer, orientation: DeviceOrientation, maxWidth: Int?, format: Format) -> Data? {
        var image = CIImage(cvPixelBuffer: pixelBuffer)
        if let cg = CGImagePropertyOrientation(rawValue: UInt32(orientation.rawValue)), cg != .up {
            image = image.oriented(cg)
        }
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        if let maxWidth, maxWidth > 0, image.extent.width > CGFloat(maxWidth) {
            let s = CGFloat(maxWidth) / image.extent.width
            image = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
            image = image.cropped(to: CGRect(x: 0, y: 0, width: floor(image.extent.width), height: floor(image.extent.height)))
        }
        guard let cg = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return Self.encode(cg, format: format)
    }

    public static func encode(_ image: CGImage, format: Format) -> Data? {
        let data = NSMutableData()
        let type: UTType
        var props: [CFString: Any] = [:]
        switch format {
        case .png: type = .png
        case .jpeg(let q): type = .jpeg; props[kCGImageDestinationLossyCompressionQuality] = q
        }
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    /// Re-encodes an image (e.g. a CoreDevice screenshot) as PNG, scaled down to `maxWidth` if it is wider.
    public static func scaledPNG(_ data: Data, maxWidth: Int?) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        guard let maxWidth, maxWidth > 0, image.width > maxWidth else { return encode(image, format: .png) }
        let w = maxWidth, h = max(1, Int((Double(image.height) * Double(maxWidth) / Double(image.width)).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage().flatMap { encode($0, format: .png) }
    }

    /// Width and height of an encoded image.
    public static func pixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }
}
