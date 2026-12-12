import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Draws one Demo picture: the background, the device rim, the screen picture clipped to its rounded corners, the
/// cutout or camera, and touch marks. Core Image on the GPU; the fixed parts are drawn once per look.
public final class DemoCompositor {
    public let canvas: CGSize
    public let dark: Bool
    private let context: CIContext
    private var cachedLook: DemoDeviceLook?
    private var layout: DemoLayout?
    private var base: CIImage?
    private var mask: CIImage?
    private var overlay: CIImage?
    private let markSprite: CIImage
    private static let spriteSize = 128.0

    /// `dark`: a dark background (the Mac's dark appearance when the recording started), else a light one.
    public init(canvas: CGSize, dark: Bool) {
        self.canvas = canvas
        self.dark = dark
        context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
        markSprite = Self.drawSprite()
    }

    public var currentLayout: DemoLayout? { layout }

    /// Renders into `output` (BGRA, canvas size). `picture` is the device's screen buffer and `orientation` how it
    /// must be turned to look upright.
    public func render(picture: CVPixelBuffer?, orientation: DeviceOrientation, look: DemoDeviceLook, marks: [TouchMarks.Mark],
                       into output: CVPixelBuffer) {
        if look != cachedLook { prepare(look) }
        guard let layout, let base, let mask, let overlay else { return }
        let h = canvas.height
        var image = base
        if let picture {
            var screen = CIImage(cvPixelBuffer: picture)
            if let o = CGImagePropertyOrientation(rawValue: UInt32(orientation.rawValue)), o != .up { screen = screen.oriented(o) }
            let e = screen.extent
            let r = layout.screen
            // Core Image's origin is bottom left.
            screen = screen.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)
                .concatenating(CGAffineTransform(scaleX: r.width / max(1, e.width), y: r.height / max(1, e.height)))
                .concatenating(CGAffineTransform(translationX: r.minX, y: h - r.maxY)))
            image = screen.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: base, kCIInputMaskImageKey: mask])
        }
        image = overlay.composited(over: image)
        let diameter = max(28, 44 * layout.scale)
        for m in marks {
            let p = layout.canvasPoint(points: m.point, screenPoints: look.screenPoints)
            let size = diameter * m.scale
            let k = size / Self.spriteSize
            let sprite = markSprite
                .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: m.alpha)])
                .transformed(by: CGAffineTransform(scaleX: k, y: k)
                    .concatenating(CGAffineTransform(translationX: p.x - size / 2, y: h - p.y - size / 2)))
            image = sprite.composited(over: image)
        }
        context.render(image.cropped(to: CGRect(origin: .zero, size: canvas)), to: output,
                       bounds: CGRect(origin: .zero, size: canvas), colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    private func prepare(_ look: DemoDeviceLook) {
        cachedLook = look
        let l = DemoLayout(look: look, canvas: canvas)
        layout = l
        base = draw { ctx in
            // Background, then the rim lit from the top left like the window.
            ctx.setFillColor(dark ? CGColor(gray: 0.11, alpha: 1) : CGColor(gray: 0.93, alpha: 1))
            ctx.fill(CGRect(origin: .zero, size: canvas))
            let outer = CGPath(roundedRect: l.outer, cornerWidth: l.outerRadius, cornerHeight: l.outerRadius, transform: nil)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -6 * l.scale), blur: 24 * l.scale,
                          color: CGColor(gray: 0, alpha: dark ? 0.6 : 0.35))
            ctx.addPath(outer); ctx.setFillColor(CGColor(gray: 0.06, alpha: 1)); ctx.fillPath()
            ctx.restoreGState()
            ctx.saveGState()
            ctx.addPath(outer); ctx.clip()
            let colors = [CGColor(gray: 0.11, alpha: 1), CGColor(gray: 0.04, alpha: 1), CGColor(gray: 0.07, alpha: 1)] as CFArray
            if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(), colors: colors, locations: [0, 0.5, 1]) {
                ctx.drawLinearGradient(g, start: CGPoint(x: l.outer.minX, y: l.outer.minY), end: CGPoint(x: l.outer.maxX, y: l.outer.maxY), options: [])
            }
            ctx.restoreGState()
            ctx.addPath(outer)
            ctx.setStrokeColor(CGColor(gray: look.bezel > 3 ? 0.35 : 0.5, alpha: look.bezel > 3 ? 1 : 0.3))
            ctx.setLineWidth(max(1, 1.5 * l.scale / 2))
            ctx.strokePath()
            // The screen area black, seen while no picture has arrived.
            ctx.addPath(Self.screenPath(l)); ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fillPath()
        }
        mask = draw { ctx in
            ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fill(CGRect(origin: .zero, size: canvas))
            ctx.addPath(Self.screenPath(l)); ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fillPath()
        }
        overlay = draw { ctx in
            ctx.clear(CGRect(origin: .zero, size: canvas))
            for c in look.cutouts {
                let tl = l.canvasPoint(unit: CGPoint(x: c.rect.minX, y: c.rect.minY))
                let br = l.canvasPoint(unit: CGPoint(x: c.rect.maxX, y: c.rect.maxY))
                let r = CGRect(x: tl.x, y: tl.y, width: br.x - tl.x, height: br.y - tl.y)
                let radius = min(r.width, r.height) / 2
                ctx.addPath(CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fillPath()
            }
            if let dot = look.cameraDot {
                var p = l.canvasPoint(unit: dot)
                let half = look.bezel * l.scale / 2
                if dot.x <= 0 { p.x -= half } else if dot.x >= 1 { p.x += half }
                if dot.y <= 0 { p.y -= half } else if dot.y >= 1 { p.y += half }
                let d = max(5, 7 * l.scale)
                let r = CGRect(x: p.x - d / 2, y: p.y - d / 2, width: d, height: d)
                ctx.setFillColor(CGColor(gray: 0, alpha: 1)); ctx.fillEllipse(in: r)
                ctx.setStrokeColor(CGColor(gray: 0.28, alpha: 1)); ctx.setLineWidth(max(1, d * 0.18)); ctx.strokeEllipse(in: r.insetBy(dx: d * 0.09, dy: d * 0.09))
                ctx.setFillColor(CGColor(red: 0.2, green: 0.25, blue: 0.45, alpha: 0.8)); ctx.fillEllipse(in: r.insetBy(dx: d * 0.32, dy: d * 0.32))
            }
        }
    }

    private static func screenPath(_ l: DemoLayout) -> CGPath {
        let r = min(l.innerRadius, min(l.screen.width, l.screen.height) / 2)
        return CGPath(roundedRect: l.screen, cornerWidth: r, cornerHeight: r, transform: nil)
    }

    /// Draws with a top-left origin into a canvas-size image.
    private func draw(_ body: (CGContext) -> Void) -> CIImage? {
        guard let ctx = CGContext(data: nil, width: Int(canvas.width), height: Int(canvas.height), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: canvas.height)
        ctx.scaleBy(x: 1, y: -1)
        body(ctx)
        return ctx.makeImage().map { CIImage(cgImage: $0) }
    }

    /// A touch mark: a light disc with a soft grey ring, readable on light and dark screens.
    private static func drawSprite() -> CIImage {
        let s = Int(spriteSize)
        let ctx = CGContext(data: nil, width: s, height: s, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let r = CGRect(x: 0, y: 0, width: spriteSize, height: spriteSize)
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 0.35)); ctx.fillEllipse(in: r)
        ctx.setFillColor(CGColor(gray: 1, alpha: 0.75)); ctx.fillEllipse(in: r.insetBy(dx: spriteSize * 0.1, dy: spriteSize * 0.1))
        return CIImage(cgImage: ctx.makeImage()!)
    }
}

/// Encodes Demo pictures with the hardware video encoder (HEVC, else H.264) for `RecordingWriter`.
public final class DemoEncoder: @unchecked Sendable {
    public let codec: VideoCodec
    private let session: VTCompressionSession
    /// Called on the encoder's thread with each encoded frame and its format.
    public var onFrame: (@Sendable (VideoFrame, CMVideoFormatDescription) -> Void)?

    public init(width: Int, height: Int, fps: Int = 60) throws {
        var made: (VTCompressionSession, VideoCodec)?
        for codec in [VideoCodec.hevc, .h264] {
            var s: VTCompressionSession?
            let spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
            let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey: width,
                                          kCVPixelBufferHeightKey: height, kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
            let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                    codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                                    encoderSpecification: spec as CFDictionary, imageBufferAttributes: attrs as CFDictionary,
                                                    compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
            if status == noErr, let s { made = (s, codec); break }
        }
        guard let (session, codec) = made else { throw RecordingWriter.WriterError("This Mac has no hardware video encoder for this size.") }
        self.session = session
        self.codec = codec
        let pixelsPerSecond = Double(width * height * fps)
        let bitRate = min(40_000_000, max(4_000_000, pixelsPerSecond * (codec == .hevc ? 0.05 : 0.08)))
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 2,
            kVTCompressionPropertyKey_AverageBitRate: Int(bitRate),
            kVTCompressionPropertyKey_ProfileLevel: codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel,
        ]
        VTSessionSetProperties(session, propertyDictionary: props as CFDictionary)
        VTCompressionSessionPrepareToEncodeFrames(session)
    }

    /// A buffer to draw the next picture into (from the encoder's own pool, no copies).
    public func makeBuffer() -> CVPixelBuffer? {
        guard let pool = VTCompressionSessionGetPixelBufferPool(session) else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }

    public func encode(_ buffer: CVPixelBuffer, micros: UInt64) {
        VTCompressionSessionEncodeFrame(session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: CMTimeValue(micros), timescale: 1_000_000),
                                        duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self, let out = Self.videoFrame(sample) else { return }
            self.onFrame?(out.0, out.1)
        }
    }

    /// Waits for every frame given so far, then stops the encoder.
    public func finish() {
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
    }

    /// An encoder's sample buffer as a `VideoFrame` (AVCC data, keyframe flag) and its format.
    public static func videoFrame(_ sample: CMSampleBuffer) -> (VideoFrame, CMVideoFormatDescription)? {
        guard let format = CMSampleBufferGetFormatDescription(sample), let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let ok = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
        guard ok == noErr else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let pts = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample), timescale: 1_000_000, method: .default)
        return (VideoFrame(ptsMicroseconds: UInt64(max(0, pts.value)), isKeyframe: key, data: data), format)
    }
}

/// A Demo recording's picture path: keeps the newest screen picture and the touch marks, draws the canvas up to
/// `fps` times a second when something changed (a new picture, a mark moving or fading), encodes it on the hardware
/// encoder and hands it to the writer. Times are the Mac's monotonic clock (µs). Thread-safe.
public final class DemoRecorder: @unchecked Sendable {
    public let canvas: CGSize
    public let codec: VideoCodec
    private let queue = DispatchQueue(label: "mirrorhowl.recording.demo", qos: .userInitiated)
    private let compositor: DemoCompositor
    private let encoder: DemoEncoder
    private let writer: RecordingWriter
    private var timer: DispatchSourceTimer?
    // Only on `queue`.
    private var picture: CVPixelBuffer?
    private var orientation: DeviceOrientation = .up
    private var look: DemoDeviceLook
    private var marks = TouchMarks()
    private var dirty = true
    private var lastRender: UInt64 = 0
    private var stopped = false
    public private(set) var renderedFrames = 0

    public init(look: DemoDeviceLook, pixelsPerPoint: Double, dark: Bool, writer: RecordingWriter, fps: Int = 60) throws {
        canvas = DemoLayout.canvas(for: look, pixelsPerPoint: pixelsPerPoint)
        compositor = DemoCompositor(canvas: canvas, dark: dark)
        encoder = try DemoEncoder(width: Int(canvas.width), height: Int(canvas.height), fps: fps)
        codec = encoder.codec
        self.look = look
        self.writer = writer
        encoder.onFrame = { frame, format in writer.append(frame, format: format, orientation: .up) }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(fps), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    /// A new screen picture (decoded), turned upright by `orientation`.
    public func update(picture: CVPixelBuffer, orientation: DeviceOrientation) {
        nonisolated(unsafe) let pb = picture
        queue.async { self.picture = pb; self.orientation = orientation; self.dirty = true }
    }

    /// The device turned or its look changed (the canvas stays; the device is fitted into it).
    public func update(look: DemoDeviceLook) {
        queue.async { if self.look != look { self.look = look; self.dirty = true } }
    }

    /// Touch input, in device points of the upright screen.
    public func touch(_ change: @escaping @Sendable (inout TouchMarks, UInt64) -> Void) {
        queue.async { change(&self.marks, MonoClock.nowMicros()); self.dirty = true }
    }

    /// The screen size in points the marks use (from the current look).
    public var screenPoints: CGSize { queue.sync { look.screenPoints } }

    /// Stops drawing and waits until every picture is encoded and handed to the writer.
    public func stop() {
        queue.sync {
            stopped = true
            timer?.cancel()
            timer = nil
        }
        encoder.finish()
    }

    private func tick() {
        guard !stopped else { return }
        let now = MonoClock.nowMicros()
        // A still screen is drawn again once a second, so the file keeps going even without changes.
        guard dirty || marks.isActive || now - lastRender > 1_000_000 else { return }
        dirty = false
        lastRender = now
        guard let out = encoder.makeBuffer() else { return }
        compositor.render(picture: picture, orientation: orientation, look: look, marks: marks.marks(at: now), into: out)
        encoder.encode(out, micros: now)
        renderedFrames += 1
    }
}
