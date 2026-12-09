import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import SwiftUI
import MirrorKit

/// Pro preview tools computed on the Mac from the decoded camera frames (about 4 times a second, small copies):
/// a luminance histogram, zebra stripes on clipped highlights, and focus peaking (sharp edges tinted red).
final class CameraAnalyzer: @unchecked Sendable {
    struct Options: Equatable, Sendable { var histogram = false, zebra = false, peaking = false; var any: Bool { histogram || zebra || peaking } }

    struct Result: @unchecked Sendable {
        var histogram: [Double]
        /// Zebra and peaking, same framing as the picture, transparent elsewhere.
        var overlay: CGImage?
    }

    var onResult: (@Sendable (Result) -> Void)?
    private let lock = NSLock()
    private var options = Options()
    private var lastRun = Date.distantPast
    private var busy = false
    private let queue = DispatchQueue(label: "devicemirroring.camera.analysis", qos: .utility)
    private let context = CIContext(options: [.cacheIntermediates: false])

    func set(_ o: Options) { lock.withLock { options = o } }

    func submit(_ frame: DecodedFrame) {
        let go = lock.withLock { () -> Options? in
            guard options.any, !busy, Date().timeIntervalSince(lastRun) > 0.25 else { return nil }
            busy = true
            lastRun = Date()
            return options
        }
        guard let opts = go else { return }
        queue.async {
            let r = self.analyze(frame, opts)
            self.lock.withLock { self.busy = false }
            if let r { self.onResult?(r) }
        }
    }

    private func analyze(_ frame: DecodedFrame, _ o: Options) -> Result? {
        var image = CIImage(cvPixelBuffer: frame.pixelBuffer)
        let scale = min(1, 480 / max(1, image.extent.width))
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let extent = image.extent.integral
        let mono = image.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0])

        var histogram: [Double] = []
        if o.histogram {
            let h = CIFilter.areaHistogram()
            h.inputImage = mono
            h.extent = extent
            h.count = 64
            h.scale = 1
            if let out = h.outputImage {
                var bins = [Float](repeating: 0, count: 64 * 4)
                context.render(out, toBitmap: &bins, rowBytes: 64 * 16, bounds: CGRect(x: 0, y: 0, width: 64, height: 1), format: .RGBAf, colorSpace: nil)
                let reds = stride(from: 0, to: bins.count, by: 4).map { Double(bins[$0]) }
                let peak = max(reds.max() ?? 1, 1e-9)
                histogram = reds.map { $0 / peak }
            }
        }

        var layers: [CIImage] = []
        let clear = CIImage(color: .clear).cropped(to: extent)
        if o.peaking {
            let edges = mono.applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 6]).cropped(to: extent)
            let mask = edges.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.25])
            let red = CIImage(color: CIColor(red: 1, green: 0.15, blue: 0.1, alpha: 1)).cropped(to: extent)
            layers.append(red.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: mask]))
        }
        if o.zebra {
            let mask = mono.applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.95]).cropped(to: extent)
            let stripes = CIFilter.stripesGenerator()
            stripes.color0 = CIColor(red: 1, green: 1, blue: 1, alpha: 0.85)
            stripes.color1 = CIColor(red: 0, green: 0, blue: 0, alpha: 0)
            stripes.width = 4
            stripes.sharpness = 1
            if let s = stripes.outputImage?.transformed(by: CGAffineTransform(rotationAngle: .pi / 4)).cropped(to: extent) {
                layers.append(s.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: mask]))
            }
        }
        var overlay: CGImage?
        if !layers.isEmpty {
            let combined = layers.dropFirst().reduce(layers[0]) { $1.composited(over: $0) }
            overlay = context.createCGImage(combined, from: extent)
        }
        return Result(histogram: histogram, overlay: overlay)
    }
}

/// Draws the Pro tools over the camera picture: grid, zebra/peaking overlay, histogram.
struct CameraToolsOverlay: View {
    let device: DeviceController
    let fill: Bool
    let mirrored: Bool

    var body: some View {
        GeometryReader { geo in
            let pic = device.cameraSize
            let rect = Self.pictureRect(view: geo.size, picture: pic, fill: fill)
            ZStack(alignment: .bottomLeading) {
                if let overlay = device.analysisOverlay {
                    Image(decorative: overlay, scale: 1)
                        .resizable()
                        .frame(width: rect.width, height: rect.height)
                        .scaleEffect(x: mirrored ? -1 : 1, y: 1)
                        .position(x: rect.midX, y: rect.midY)
                }
                if device.cameraTools.grid {
                    Path { p in
                        for i in 1...2 {
                            let x = rect.minX + rect.width * CGFloat(i) / 3, y = rect.minY + rect.height * CGFloat(i) / 3
                            p.move(to: CGPoint(x: x, y: rect.minY)); p.addLine(to: CGPoint(x: x, y: rect.maxY))
                            p.move(to: CGPoint(x: rect.minX, y: y)); p.addLine(to: CGPoint(x: rect.maxX, y: y))
                        }
                    }
                    .stroke(Color.white.opacity(0.45), lineWidth: 0.75)
                }
                if device.cameraTools.histogram, !device.histogram.isEmpty {
                    HistogramView(values: device.histogram)
                        .frame(width: 128, height: 48)
                        .padding(10)
                }
            }
            .clipped()
            .allowsHitTesting(false)
        }
    }

    static func pictureRect(view: CGSize, picture: CGSize, fill: Bool) -> CGRect {
        guard picture.width > 0, picture.height > 0 else { return CGRect(origin: .zero, size: view) }
        let s = fill ? max(view.width / picture.width, view.height / picture.height) : min(view.width / picture.width, view.height / picture.height)
        let w = picture.width * s, h = picture.height * s
        return CGRect(x: (view.width - w) / 2, y: (view.height - h) / 2, width: w, height: h)
    }
}

struct HistogramView: View {
    let values: [Double]

    var body: some View {
        Canvas { ctx, size in
            let w = size.width / CGFloat(max(values.count, 1))
            var p = Path()
            for (i, v) in values.enumerated() {
                p.addRect(CGRect(x: CGFloat(i) * w, y: size.height * (1 - CGFloat(v)), width: max(w - 0.5, 0.5), height: size.height * CGFloat(v)))
            }
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black.opacity(0.45)))
            ctx.fill(p, with: .color(.white.opacity(0.8)))
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}
