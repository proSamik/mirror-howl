import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import MirrorKit

/// Shows the iPad screen and turns mouse and keyboard input into Agent Bridge calls.
/// Click = tap, drag = swipe, hold = long press, typing = text. Option-drag the picture out to get a PNG.
/// Drop files on it to send them to the iPad.
struct MirrorView: NSViewRepresentable {
    let device: DeviceController
    var onDropFiles: ([URL]) -> Void = { _ in }

    func makeNSView(context: Context) -> MirrorNSView {
        let view = MirrorNSView(displayLayer: device.makeScreenLayer())
        configure(view)
        return view
    }

    func updateNSView(_ view: MirrorNSView, context: Context) {
        configure(view)
    }

    private func configure(_ view: MirrorNSView) {
        view.uprightSize = device.screenSize
        view.orientation = device.screenOrientation
        view.deviceSize = device.deviceSizePoints
        let device = device
        // Mouse input goes through the device's InputBackend (WebDriverAgent today, CoreDevice HID later).
        view.onTap = { p in device.input("Tap (\(Int(p.x)), \(Int(p.y)))") { try await $0.tap(x: p.x, y: p.y) } }
        view.onLongPress = { p, s in device.input("Long press") { try await $0.longPress(x: p.x, y: p.y, seconds: s) } }
        view.onSwipe = { a, b, s in device.input("Swipe") { try await $0.swipe(fromX: a.x, fromY: a.y, toX: b.x, toY: b.y, seconds: s) } }
        // With fast touch the finger follows the mouse live (like iPhone Mirroring); the above is the Agent Bridge path.
        view.liveTouchAvailable = { device.liveTouchAvailable }
        view.onLiveTouch = { device.liveTouch($0) }
        view.onKeyWindow = { device.windowKeyChanged($0) }
        view.onText = { device.type($0) }
        view.makePNG = { device.currentFramePNG() }
        view.deviceName = device.name
        view.onDropFiles = onDropFiles
        view.needsLayout = true
    }
}

final class MirrorNSView: NSView, NSDraggingSource {
    let displayLayer: AVSampleBufferDisplayLayer
    var uprightSize: CGSize = .zero { didSet { if uprightSize != oldValue { needsLayout = true } } }
    var orientation: DeviceOrientation = .up { didSet { if orientation != oldValue { needsLayout = true } } }
    var deviceSize: CGSize = .zero

    var onTap: ((CGPoint) -> Void)?
    var onLongPress: ((CGPoint, Double) -> Void)?
    var onSwipe: ((CGPoint, CGPoint, Double) -> Void)?
    var liveTouchAvailable: (() -> Bool)?
    var onLiveTouch: (([LiveTouchEvent]) -> Void)?
    var onKeyWindow: ((Bool) -> Void)?
    var onText: ((String) -> Void)?
    var onDropFiles: (([URL]) -> Void)?
    var makePNG: (() -> Data?)?
    var deviceName = "Device"

    private var downPoint: CGPoint?
    /// Live touch for the current mouse press (decided at mouseDown).
    private var live = false
    private var tracker = MouseTouchTracker()
    private var flushScheduled = false
    private var scrollSynth: ScrollTouchSynth?
    private var wheelTimer: Timer?
    private var isKey = false { didSet { if isKey != oldValue { onKeyWindow?(isKey) } } }
    private var keyObservers: [NSObjectProtocol] = []
    private var downTime: TimeInterval = 0
    private var exporting = false
    private var dropHighlight = false { didSet { layer?.borderWidth = dropHighlight ? 4 : 0 } }

    init(displayLayer: AVSampleBufferDisplayLayer) {
        self.displayLayer = displayLayer
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        displayLayer.removeFromSuperlayer()
        layer?.addSublayer(displayLayer)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// The whole view takes the clicks (the display layer is not a view, but be explicit).
    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    var mapper: CoordinateMapper {
        CoordinateMapper(viewSize: bounds.size, contentSize: uprightSize, deviceSize: deviceSize)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let rect = mapper.contentRect
        layer?.cornerRadius = 0 // the window's device frame rounds the corners
        // The layer shows the raw (unrotated) picture; rotate it so the iPad content looks upright.
        let raw = orientation.isLandscape ? CGSize(width: rect.height, height: rect.width) : rect.size
        displayLayer.setAffineTransform(.identity)
        displayLayer.bounds = CGRect(origin: .zero, size: raw)
        displayLayer.position = CGPoint(x: rect.midX, y: bounds.height - rect.midY)
        displayLayer.setAffineTransform(CGAffineTransform(rotationAngle: Self.rotation(for: orientation)))
        CATransaction.commit()
    }

    /// Angle (radians, counter-clockwise positive in this unflipped view) that makes the picture upright.
    static func rotation(for orientation: DeviceOrientation) -> CGFloat {
        switch orientation {
        case .up: return 0
        case .down: return .pi
        case .right: return -.pi / 2 // content must turn 90 degrees clockwise
        case .left: return .pi / 2
        }
    }

    /// View point with the origin at the top left, as the mapper expects.
    func topLeftPoint(windowPoint: NSPoint) -> CGPoint {
        let p = convert(windowPoint, from: nil)
        return CGPoint(x: p.x, y: bounds.height - p.y)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let p = topLeftPoint(windowPoint: event.locationInWindow)
        let device = mapper.devicePoint(fromView: p)
        traceInput("mouseDown view=(\(Int(p.x)),\(Int(p.y))) bounds=\(Int(bounds.width))x\(Int(bounds.height)) content=\(Int(uprightSize.width))x\(Int(uprightSize.height)) deviceSize=\(Int(deviceSize.width))x\(Int(deviceSize.height)) device=\(device.map { "(\(Int($0.x)),\(Int($0.y)))" } ?? "outside")")
        exporting = false
        guard let device else { downPoint = nil; return }
        downPoint = p
        downTime = event.timestamp
        ripple(at: p)
        live = liveTouchAvailable?() == true && !event.modifierFlags.contains(.option)
        if live {
            endScroll()
            onLiveTouch?(tracker.down(x: device.x, y: device.y, at: event.timestamp))
        }
    }

    /// A short ripple where the click landed, drawn at once on the Mac (the device answers about a second later).
    private func ripple(at topLeft: CGPoint) {
        guard let host = layer else { return }
        let r: CGFloat = 20
        let dot = CAShapeLayer()
        dot.path = CGPath(ellipseIn: CGRect(x: -r, y: -r, width: 2 * r, height: 2 * r), transform: nil)
        dot.fillColor = NSColor.white.withAlphaComponent(0.35).cgColor
        dot.strokeColor = NSColor.white.withAlphaComponent(0.8).cgColor
        dot.lineWidth = 1.5
        dot.position = CGPoint(x: topLeft.x, y: bounds.height - topLeft.y)
        host.addSublayer(dot)
        CATransaction.begin()
        CATransaction.setCompletionBlock { dot.removeFromSuperlayer() }
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.4
        scale.toValue = 1.5
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.9
        fade.toValue = 0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.4
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        dot.opacity = 0
        dot.add(group, forKey: "ripple")
        CATransaction.commit()
    }

    override func mouseDragged(with event: NSEvent) {
        if live, downPoint != nil {
            let d = mapper.clampedDevicePoint(fromView: topLeftPoint(windowPoint: event.locationInWindow))
            onLiveTouch?(tracker.drag(x: d.x, y: d.y, at: event.timestamp))
            scheduleFlush()
            return
        }
        guard event.modifierFlags.contains(.option), downPoint != nil, !exporting else { return }
        exporting = true
        downPoint = nil
        startExportDrag(event)
    }

    /// The newest position held back by the 120 Hz limit goes out a moment later (the mouse may have stopped).
    private func scheduleFlush() {
        guard tracker.hasPending, !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + tracker.nextFlushDelay) { [weak self] in
            guard let self else { return }
            self.flushScheduled = false
            self.onLiveTouch?(self.tracker.flush(at: ProcessInfo.processInfo.systemUptime))
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let start = downPoint else { traceInput("mouseUp ignored (no matching mouseDown in the picture)"); return }
        downPoint = nil
        if live {
            live = false
            let d = mapper.clampedDevicePoint(fromView: topLeftPoint(windowPoint: event.locationInWindow))
            onLiveTouch?(tracker.up(x: d.x, y: d.y, at: event.timestamp))
            return
        }
        let end = topLeftPoint(windowPoint: event.locationInWindow)
        let held = event.timestamp - downTime
        let moved = hypot(end.x - start.x, end.y - start.y)
        let m = mapper
        guard let from = m.devicePoint(fromView: start) else { return }
        traceInput("mouseUp moved=\(Int(moved)) held=\(String(format: "%.2f", held))s")
        if moved < 5 {
            if held >= 0.5 { onLongPress?(from, min(held, 10)) } else { onTap?(from) }
        } else {
            onSwipe?(from, m.clampedDevicePoint(fromView: end), min(max(held, 0.1), 3))
        }
    }

    // MARK: Scrolling (trackpad and mouse wheel) as a touch drag, with live touch

    override func scrollWheel(with event: NSEvent) {
        guard liveTouchAvailable?() == true, !live, deviceSize.width > 0 else { super.scrollWheel(with: event); return }
        let m = mapper
        let p = m.clampedDevicePoint(fromView: topLeftPoint(windowPoint: event.locationInWindow))
        // View points per device point (the window zoom).
        let zoom = max(0.01, m.contentRect.width / max(1, deviceSize.width))
        if scrollSynth == nil || scrollSynth?.isActive == false {
            scrollSynth = ScrollTouchSynth(width: deviceSize.width, height: deviceSize.height)
        }
        let phase: ScrollTouchSynth.Phase
        var dx = Double(event.scrollingDeltaX), dy = Double(event.scrollingDeltaY)
        if !event.momentumPhase.isEmpty {
            phase = .momentum
        } else if event.phase.contains(.began) {
            phase = .began
        } else if event.phase.contains(.changed) {
            phase = .changed
        } else if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            phase = .ended
        } else if event.phase.isEmpty && !event.hasPreciseScrollingDeltas {
            phase = .wheel // a mouse wheel: line deltas
            dx = Double(event.deltaX); dy = Double(event.deltaY)
        } else if event.phase.isEmpty {
            phase = .wheel // smooth wheel without phases: treat points as a fraction of a line
            dx /= 40; dy /= 40
        } else {
            return // mayBegin and the like
        }
        if phase != .wheel { dx /= zoom; dy /= zoom }
        guard var synth = scrollSynth else { return }
        let events = synth.scroll(phase: phase, dx: dx, dy: dy, pointerX: p.x, pointerY: p.y, at: event.timestamp)
        scrollSynth = synth
        onLiveTouch?(events)
        if phase == .wheel { startWheelTimer() }
    }

    private func startWheelTimer() {
        guard wheelTimer == nil else { return }
        wheelTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard var synth = self.scrollSynth else { self.wheelTimer?.invalidate(); self.wheelTimer = nil; return }
                let events = synth.tick(at: ProcessInfo.processInfo.systemUptime)
                self.scrollSynth = synth
                self.onLiveTouch?(events)
                if !synth.isActive { self.wheelTimer?.invalidate(); self.wheelTimer = nil }
            }
        }
    }

    private func endScroll() {
        guard var synth = scrollSynth else { return }
        onLiveTouch?(synth.end())
        scrollSynth = nil
        wheelTimer?.invalidate()
        wheelTimer = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for o in keyObservers { NotificationCenter.default.removeObserver(o) }
        keyObservers = []
        guard let window else { isKey = false; return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            keyObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.isKey = self?.window?.isKeyWindow == true }
            })
        }
        isKey = window.isKeyWindow
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { super.keyDown(with: event); return }
        switch event.keyCode {
        case 51: onText?("\u{8}") // Delete
        case 36, 76: onText?("\n") // Return, Enter
        case 48: onText?("\t")
        case 53: break // Escape
        default:
            let text = (event.characters ?? "").unicodeScalars.filter { !(0xF700...0xF8FF).contains($0.value) }
            if !text.isEmpty { onText?(String(String.UnicodeScalarView(text))) }
        }
    }

    // MARK: Drag the picture out (Option-drag)

    private func startExportDrag(_ event: NSEvent) {
        guard let png = makePNG?() else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Drag-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(FileNames.sanitize(deviceName)) Screenshot \(DeviceController.stampFormatter.string(from: Date())).png")
        guard (try? png.write(to: url)) != nil else { return }
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        let r = mapper.contentRect
        let imageRect = NSRect(x: r.minX, y: bounds.height - r.maxY, width: r.width, height: r.height)
        item.setDraggingFrame(imageRect, contents: NSImage(data: png))
        traceInput("export drag \(url.lastPathComponent)")
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    // MARK: Drop files in

    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        (info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSource as? MirrorNSView !== self, !fileURLs(sender).isEmpty else { return [] }
        dropHighlight = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { dropHighlight = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropHighlight = false
        let urls = fileURLs(sender)
        guard !urls.isEmpty else { return false }
        traceInput("dropped \(urls.count) files")
        onDropFiles?(urls)
        return true
    }
}

/// Camera picture.
struct CameraView: NSViewRepresentable {
    let device: DeviceController
    /// Mirror the preview (front camera, like a selfie view). The stream itself is never mirrored.
    var mirrored = false
    /// Crop to fill (camera-only window, which keeps the device's shape).
    var fill = false

    func makeNSView(context: Context) -> NSView {
        let view = LayerHostView()
        view.hosted = device.makeCameraLayer(fill: fill)
        view.mirrored = mirrored
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? LayerHostView)?.mirrored = mirrored
    }

    final class LayerHostView: NSView {
        var hosted: CALayer? {
            didSet {
                wantsLayer = true
                layer?.backgroundColor = NSColor.black.cgColor
                layer?.cornerRadius = 8
                layer?.masksToBounds = true
                if let hosted { hosted.removeFromSuperlayer(); layer?.addSublayer(hosted) }
            }
        }

        var mirrored = false { didSet { if mirrored != oldValue { needsLayout = true } } }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hosted?.setAffineTransform(.identity)
            hosted?.frame = bounds
            hosted?.setAffineTransform(mirrored ? CGAffineTransform(scaleX: -1, y: 1) : .identity)
            CATransaction.commit()
        }
    }
}
