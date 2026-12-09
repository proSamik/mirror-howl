import AppKit
import AVFoundation
import Foundation
import Network
import Observation
import os
import MirrorKit

let inputLog = Logger(subsystem: "DeviceMirroring", category: "input")

/// Input trace: unified log (Console, subsystem DeviceMirroring, category input) and, in Debug builds, stderr.
func traceInput(_ message: String) {
    inputLog.info("\(message, privacy: .public)")
    #if DEBUG
    FileHandle.standardError.write(Data("[input] \(message)\n".utf8))
    #endif
}
let agentLog = Logger(subsystem: "DeviceMirroring", category: "agent")

/// A file going to or coming from the iPad, for the progress list.
struct TransferItem: Identifiable, Equatable {
    enum Direction { case toIPad, fromIPad }
    let id: String
    var name: String
    var direction: Direction
    var progress: Double
    var status: String
    var done: Bool
}

/// One iPad: its screen and camera streams, its info and its Agent Bridge (WebDriverAgent) client.
@MainActor
@Observable
final class DeviceController: Identifiable {
    let id: String
    var name: String
    var info: DeviceInfo?
    /// Connections from this iPad, by role.
    private(set) var peers: [UUID: PeerRole] = [:]
    @ObservationIgnored private var appPeer: PeerConnection?
    @ObservationIgnored private var broadcastPeer: PeerConnection?

    // Streams
    var screenSize: CGSize = .zero
    /// How the picture must be turned to look upright: the frame's own mark, corrected for iPadOS 27 (see
    /// DeviceFrame.pictureOrientation).
    var screenOrientation: DeviceOrientation {
        DeviceFrame.pictureOrientation(tagged: taggedOrientation, interface: interfaceOrientation, model: info?.model ?? "")
    }
    /// The orientation mark on the last screen frame.
    var taggedOrientation: DeviceOrientation = .up
    var cameraSize: CGSize = .zero
    var cameraOn = false
    var cameraPosition: CameraPosition = .front
    /// Sharing is on: the broadcast extension is connected. ReplayKit sends few or no frames while the screen does not
    /// change, so this does not wait for a frame (an Agent Bridge screenshot fills in until the first one).
    var hasScreen: Bool { peers.values.contains(.broadcast) }
    /// A decoded stream picture exists.
    var hasScreenPicture: Bool { screenSize != .zero }
    var hasCamera: Bool { cameraSize != .zero && cameraOn }
    var isAppConnected: Bool { peers.values.contains(.app) }
    /// iPhone or iPad.
    var family: DeviceFamily { info?.family ?? .ipad }
    @ObservationIgnored private let screenSlot = LatestFrameSlot()
    @ObservationIgnored private let cameraSlot = LatestFrameSlot()
    /// Glass-to-glass video latency (ms) and the last input latency, for the overlay and the log.
    @ObservationIgnored private(set) var videoLatency = RollingStats(capacity: 300)
    /// The same, per transport ("UDP", "TCP"), to compare them.
    @ObservationIgnored var latencyByTransport: [String: RollingStats] = [:]
    /// How the screen video arrives now: "UDP" or "TCP".
    var screenTransport: String { broadcastPeer?.transport(.screen) ?? "TCP" }
    @ObservationIgnored private(set) var lastInputMilliseconds: Int?
    @ObservationIgnored private var lastLatencyLog = Date()
    @ObservationIgnored private var bytesAtLastLog = 0
    var pathDescription: String { broadcastPeer?.pathDescription ?? appPeer?.pathDescription ?? "not connected" }

    /// Camera frames for the Mac camera extension (set by MacCamera).
    @ObservationIgnored let cameraTap = FrameTap()
    @ObservationIgnored let screenDecoder = H264Decoder()
    @ObservationIgnored let cameraDecoder = H264Decoder()
    /// One display layer per window showing this device (a CALayer can only be in one view), fed the same frames.
    @ObservationIgnored private let screenLayers = NSHashTable<AVSampleBufferDisplayLayer>.weakObjects()
    @ObservationIgnored private let cameraLayers = NSHashTable<AVSampleBufferDisplayLayer>.weakObjects()

    /// A new layer for a window, showing the latest picture at once.
    func makeScreenLayer() -> AVSampleBufferDisplayLayer {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resize
        // Sharp at any window size: high-quality filtering, drawn at the display's backing scale.
        layer.minificationFilter = .trilinear
        layer.magnificationFilter = .linear
        layer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
        screenLayers.add(layer)
        if let f = screenDecoder.latestFrame, let s = H264Decoder.displaySample(for: f.pixelBuffer) { layer.sampleBufferRenderer.enqueue(s) }
        return layer
    }

    /// `fill`: crop to fill (camera shown in the device's own shape); otherwise fit.
    func makeCameraLayer(fill: Bool = false) -> AVSampleBufferDisplayLayer {
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        cameraLayers.add(layer)
        if let f = cameraDecoder.latestFrame, let s = H264Decoder.displaySample(for: f.pixelBuffer) { layer.sampleBufferRenderer.enqueue(s) }
        return layer
    }

    private func flushLayers(camera: Bool, removeImage: Bool) {
        for layer in (camera ? cameraLayers : screenLayers).allObjects {
            if removeImage { layer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil) } else { layer.sampleBufferRenderer.flush() }
        }
    }
    @ObservationIgnored private var lastCameraFrame = Date.distantPast
    @ObservationIgnored private let imageEncoder = FrameImageEncoder()

    // Agent Bridge
    var remoteHost: String?
    /// Address typed by the user, wins over the detected one.
    var bridgeHostOverride: String {
        didSet { UserDefaults.standard.set(bridgeHostOverride, forKey: "bridgeHost.\(id)"); rebuildBridge() }
    }
    var bridgeReady = false
    var bridgeMessage = "Not checked yet"
    var isLocked = false
    var windowSize: CGSizeValue?
    /// The interface orientation from the Agent Bridge (GET /orientation). The broadcast buffer's own orientation is
    /// not reliable for this (iPadOS 27 sends it already rotated, marked "up").
    var interfaceOrientation: MirrorKit.InterfaceOrientation?
    @ObservationIgnored private var bridge: WDAClient?
    /// A second client for status polling and other non-input calls (only session-free routes), so input never waits
    /// behind them in our queue.
    @ObservationIgnored private var statusBridge: WDAClient?
    /// Inputs queued or running (Debug overlay; stale-picture checks wait for 0).
    private(set) var inputDepth = 0
    @ObservationIgnored private var lastInputAt = Date.distantPast
    @ObservationIgnored private var bridgeShotInFlight = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var actionTask: Task<Void, Never>?
    @ObservationIgnored private var pendingText = ""
    @ObservationIgnored private var textTask: Task<Void, Never>?
    @ObservationIgnored private var lastWake = Date.distantPast

    /// Short feedback shown at the bottom of the window, then faded out.
    var toast: String?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    /// A button on the toast.
    enum ToastAction: Equatable {
        case reveal(URL)
        case openControlCenter
        var title: String {
            switch self {
            case .reveal: return "Show in Finder"
            case .openControlCenter: return "Open Control Center"
            }
        }
    }
    var toastAction: ToastAction?

    func showToast(_ text: String, seconds: Double = 4, action: ToastAction? = nil) {
        toast = text
        toastAction = action
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.toast = nil
            self?.toastAction = nil
        }
    }

    func runToastAction(_ action: ToastAction) {
        switch action {
        case .reveal(let url): NSWorkspace.shared.activateFileViewerSelecting([url])
        case .openControlCenter: system(.controlCenter)
        }
        toast = nil
        toastAction = nil
    }

    // MARK: Screen or camera, screenshot, rotation

    /// What the main view shows when both streams run.
    enum MainView: String { case screen, camera }
    var mainView: MainView = .screen

    /// Shows the camera in the main view, starting it only if it is off.
    func showCamera() {
        mainView = .camera
        guard !cameraOn else { return }
        Task { [weak self] in
            do { _ = try await self?.setCamera(on: true, position: .front) }
            catch { self?.showToast(FriendlyError.text(for: error, context: "start camera")); self?.mainView = .screen }
        }
    }

    /// Bumped to flash the window after a screenshot.
    var flashCount = 0

    /// Saves the current stream frame (full resolution) to the received folder, flashes and offers Show in Finder.
    func takeScreenshot() {
        Task { [weak self] in
            guard let self else { return }
            do {
                let url = try await self.saveScreenshot()
                self.flashCount += 1
                self.showToast("Saved \(url.lastPathComponent)", seconds: 6, action: .reveal(url))
            } catch {
                self.showToast(FriendlyError.text(for: error, device: self.family.name, context: "screenshot"))
            }
        }
    }

    /// Rotates the device (nil flips between portrait and landscape). The window follows the new shape.
    func rotate(to target: MirrorKit.InterfaceOrientation?) {
        perform("Rotate") { [weak self] bridge in
            let outcome = try await Rotation.rotate(to: target, bridge: bridge)
            await MainActor.run {
                guard let self else { return }
                switch outcome {
                case .rotated(let o): self.interfaceOrientation = o; Task { await self.refreshAfterRotation() }
                case .unchanged: break
                case .rotationLocked: self.showToast(outcome.message, seconds: 8, action: .openControlCenter)
                case .appDoesNotRotate: self.showToast(outcome.message)
                }
            }
        }
    }

    private func refreshAfterRotation() async {
        guard let bridge = statusBridge else { return }
        windowSize = try? await bridge.windowSize()
        if let o = try? await bridge.orientation() { interfaceOrientation = o }
    }

    /// Every 5 s: "video latency p50 X ms p95 Y ms, path, codec, size, Mbps" (Console, DeviceMirroring, network).
    private func logLatencyIfDue() {
        let now = Date()
        guard now.timeIntervalSince(lastLatencyLog) >= 5 else { return }
        let stats = screenDecoder.stats
        let mbps = Double(stats.bytes - bytesAtLastLog) * 8 / now.timeIntervalSince(lastLatencyLog) / 1_000_000
        lastLatencyLog = now
        bytesAtLastLog = stats.bytes
        let perTransport = latencyByTransport.keys.sorted().map { t in
            String(format: "%@ p50 %.0f p95 %.0f", t, latencyByTransport[t]?.percentile(50) ?? -1, latencyByTransport[t]?.percentile(95) ?? -1)
        }.joined(separator: ", ")
        let line = String(format: "video latency p50 %.0f ms p95 %.0f ms (%@), now %@, %@, %@, %dx%d, %.1f Mbps",
                          videoLatency.percentile(50) ?? -1, videoLatency.percentile(95) ?? -1, perTransport, screenTransport, pathDescription,
                          stats.codec == .hevc ? "HEVC" : "H.264", Int(screenSize.width), Int(screenSize.height), mbps)
        networkLog.info("\(line, privacy: .public)")
        #if DEBUG
        FileHandle.standardError.write(Data("[latency] \(line)\n".utf8))
        #endif
    }

    /// Numbers for the Debug overlay.
    func streamStats() -> (codec: VideoCodec, decodeMilliseconds: Double, frames: Int, bytes: Int, size: CGSize) {
        let s = screenDecoder.stats
        return (s.codec, s.decodeMilliseconds, s.frames, s.bytes, screenSize)
    }

    /// A small copy of the last screen picture, blurred behind the locked and idle states.
    var posterImage: NSImage?
    @ObservationIgnored private var lastPosterAt = Date.distantPast

    private func updatePoster(_ frame: DecodedFrame) {
        guard Date().timeIntervalSince(lastPosterAt) > 3 else { return }
        lastPosterAt = Date()
        if let jpeg = imageEncoder.encode(frame.pixelBuffer, orientation: frame.orientation, maxWidth: 240, format: .jpeg(quality: 0.6)) {
            posterImage = NSImage(data: jpeg)
        }
    }

    /// Shown over the stream while the stream is stale after an action (from WebDriverAgent's screenshot).
    var bridgeImage: NSImage?
    @ObservationIgnored private var lastActionAt: Date?
    @ObservationIgnored private var staleTask: Task<Void, Never>?

    // Sharing automation
    var isStartingShare = false
    var shareMessage: String?
    /// Set by MacModel from the "Start sharing automatically" setting.
    @ObservationIgnored var autoStartSharing = true
    @ObservationIgnored private var lastAutoStart = Date.distantPast
    /// When the user stopped sharing from the Mac, do not start it again by itself until they start it.
    @ObservationIgnored private var userStoppedSharing = false

    // Files
    var transfers: [TransferItem] = []
    @ObservationIgnored private var nextTransferId: UInt32 = 1
    @ObservationIgnored private let fileAcks = PendingReplies<FileAck>()
    @ObservationIgnored private let cameraReplies = PendingReplies<CameraStatus>()
    @ObservationIgnored private let capabilityReplies = PendingReplies<CameraCapabilities>()
    /// What the device camera can do and its settings (sent by the device after every change).
    var cameraCaps: CameraCapabilities?
    /// Mac-only: mirror the front camera preview like a selfie view. Never affects the webcam.
    var mirrorPreview = true

    /// Pro preview tools on the Mac (computed here from decoded frames, never sent to the device).
    struct CameraTools: Equatable { var grid = false, histogram = false, zebra = false, peaking = false }
    var cameraTools = CameraTools() {
        didSet { analyzer.set(.init(histogram: cameraTools.histogram, zebra: cameraTools.zebra, peaking: cameraTools.peaking)) }
    }
    var histogram: [Double] = []
    var analysisOverlay: CGImage?
    @ObservationIgnored let analyzer = CameraAnalyzer()

    /// Named camera presets for this device.
    var cameraPresets: [String: CameraSettings] = [:] {
        didSet { if let d = try? JSONEncoder().encode(cameraPresets) { UserDefaults.standard.set(d, forKey: "cameraPresets.\(id)") } }
    }

    func loadPresets() {
        if let d = UserDefaults.standard.data(forKey: "cameraPresets.\(id)"), let p = try? JSONDecoder().decode([String: CameraSettings].self, from: d) {
            cameraPresets = p
        }
    }

    init(id: String, name: String) {
        self.id = id
        self.name = name
        self.bridgeHostOverride = UserDefaults.standard.string(forKey: "bridgeHost.\(id)") ?? ""
        // Show only the newest frame: if the main thread is behind, older waiting frames are dropped.
        let screenSlot = screenSlot, cameraSlot = cameraSlot
        screenDecoder.onDecoded = { [weak self] frame in
            guard screenSlot.put(frame) else { return } // a present is already scheduled; it will take this one
            DispatchQueue.main.async { MainActor.assumeIsolated { if let f = screenSlot.take() { self?.present(f, camera: false) } } }
        }
        let tap = cameraTap
        let analyzer = analyzer
        analyzer.onResult = { [weak self] r in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                self.histogram = r.histogram
                self.analysisOverlay = (self.cameraTools.zebra || self.cameraTools.peaking) ? r.overlay : nil
            } }
        }
        cameraDecoder.onDecoded = { [weak self] frame in
            tap.handler?(frame) // on the decoding thread, straight to the Mac camera
            analyzer.submit(frame)
            guard cameraSlot.put(frame) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { if let f = cameraSlot.take() { self?.present(f, camera: true) } } }
        }
    }

    var isConnected: Bool { !peers.isEmpty }

    func attach(_ peer: PeerConnection, role: PeerRole) {
        peers[peer.id] = role
        if let host = peer.remoteHost { remoteHost = host }
        // A device moving its connection to another path (e.g. to peer-to-peer) opens the new one before closing the
        // old one: keep the picture and the sharing state, only ask for a keyframe on the new connection.
        let switching: Bool
        switch role {
        case .broadcast:
            switching = broadcastPeer != nil
            broadcastPeer = peer
            if !switching {
                screenDecoder.reset()
                flushLayers(camera: false, removeImage: false)
            }
            // Mid-stream (the Mac relaunched): ask for config and a keyframe right away, and show the Agent Bridge's
            // screenshot until the first frame arrives.
            peer.requestKeyframe(channel: .screen)
            if !switching { watchStaleStream(); lastScreenFrameAt = Date(); stallStage = 0 }
            shareMessage = nil
            startStallDetector()
        case .app:
            switching = appPeer != nil
            appPeer = peer
            if !switching { userStoppedSharing = false }
            peer.requestKeyframe(channel: .camera)
        }
        connectionPath = peer.pathDescription
        networkLog.info("\(self.name, privacy: .public) \(role.rawValue, privacy: .public) \(switching ? "switched to" : "connected over", privacy: .public) \(peer.pathDescription, privacy: .public)")
        rebuildBridge()
        startPolling()
        if role == .app, !switching { maybeAutoStart(reason: "the app connected") }
    }

    // MARK: Paused sharing, extension memory and stalls

    /// ReplayKit paused the broadcast (the device locked): the window says so instead of showing a frozen picture.
    var screenPaused = false
    @ObservationIgnored var extensionMemoryMB: Int?
    @ObservationIgnored var extensionPeakMB: Int?
    @ObservationIgnored var reofferUDP: ((PeerConnection) -> Void)?
    @ObservationIgnored private var lastScreenFrameAt = Date()
    @ObservationIgnored private var stallTask: Task<Void, Never>?
    @ObservationIgnored private var stallStage = 0
    @ObservationIgnored private var stallKeyframeAt = Date.distantPast

    func extensionStatusChanged(_ status: ExtensionStatus) {
        if let m = status.memoryMB { extensionMemoryMB = m }
        if let p = status.peakMB { extensionPeakMB = p }
        guard let paused = status.paused, paused != screenPaused else { return }
        screenPaused = paused
        networkLog.info("\(self.name, privacy: .public): screen sharing \(paused ? "paused (device locked?)" : "resumed", privacy: .public)")
        if !paused {
            broadcastPeer?.requestKeyframe(channel: .screen, minInterval: 0)
            lastScreenFrameAt = Date()
        }
    }

    /// Every second while the screen is shared: no frame for 2 s after an input, or for 10 s at all, asks for a
    /// keyframe; still nothing 2 s later (after an input) shows "Reconnecting video" and offers UDP again (TCP meanwhile).
    private func startStallDetector() {
        guard stallTask == nil else { return }
        stallTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.broadcastPeer != nil else { self?.stallTask = nil; return }
                self.checkStall()
            }
        }
    }

    private func checkStall() {
        guard let peer = broadcastPeer, !screenPaused, !isLocked else { stallStage = 0; return }
        let now = Date()
        let age = now.timeIntervalSince(lastScreenFrameAt)
        let afterInput = lastInputAt > lastScreenFrameAt && now.timeIntervalSince(lastInputAt) > 2
        switch stallStage {
        case 0:
            guard afterInput || age > 10 else { return }
            stallStage = afterInput ? 1 : 3
            stallKeyframeAt = now
            logStall(peer, age: age, step: afterInput ? "no frame 2 s after input, asking for a keyframe" : "no frame for 10 s, asking for a keyframe")
            peer.requestKeyframe(channel: .screen, minInterval: 0)
        case 1:
            guard now.timeIntervalSince(stallKeyframeAt) > 2, lastScreenFrameAt < stallKeyframeAt else { return }
            stallStage = 2
            logStall(peer, age: age, step: "still no frame, offering UDP again")
            showToast("Reconnecting video", seconds: 4)
            reofferUDP?(peer)
        default:
            break // waits for a frame (present resets the stage)
        }
    }

    private func logStall(_ peer: PeerConnection, age: TimeInterval, step: String) {
        let loss = peer.udpLoss(.screen).map { String(format: "%.1f%%", $0) } ?? "n/a"
        let line = String(format: "stall: %@; last frame %.1f s ago, %@ over %@, UDP loss %@, extension memory %@ MB (peak %@)",
                          step, age, peer.transport(.screen), peer.pathDescription, loss,
                          extensionMemoryMB.map(String.init) ?? "?", extensionPeakMB.map(String.init) ?? "?")
        networkLog.error("\(self.name, privacy: .public) \(line, privacy: .public)")
    }

    /// "peer-to-peer (awdl0)" or "Wi-Fi (en0)" of the newest connection, observed (Settings and the overlay show it).
    var connectionPath = "not connected"
    /// For people: "Direct (peer-to-peer)" or "Wi-Fi router".
    var connectionLabel: String { PathKind.friendly(connectionPath) }

    func detach(_ peer: PeerConnection) {
        guard let role = peers.removeValue(forKey: peer.id) else { return }
        if role == .broadcast, broadcastPeer === peer {
            broadcastPeer = nil
            screenPaused = false
            if !peer.saidGoodbye {
                // Crashed, killed (memory) or the network dropped: say so and offer Start Sharing, not a frozen picture.
                networkLog.error("\(self.name, privacy: .public): screen sharing ended without goodbye (extension memory \(self.extensionMemoryMB.map(String.init) ?? "?", privacy: .public) MB, peak \(self.extensionPeakMB.map(String.init) ?? "?", privacy: .public) MB)")
                shareMessage = "Screen sharing stopped on the \(family.name)."
            }
        }
        if role == .app, appPeer === peer {
            appPeer = nil
            fileAcks.failAll(HubError("The Device Mirroring app on \(name) disconnected."))
            cameraReplies.failAll(HubError("The Device Mirroring app on \(name) disconnected."))
            for i in transfers.indices where !transfers[i].done {
                transfers[i].done = true
                transfers[i].status = "Stopped: the app on \(name) disconnected"
            }
        }
        if role == .broadcast, !peers.values.contains(.broadcast) {
            screenDecoder.reset()
            flushLayers(camera: false, removeImage: true)
            screenSize = .zero
        }
        if role == .app, !peers.values.contains(.app) {
            cameraDecoder.reset()
            flushLayers(camera: true, removeImage: true)
            cameraSize = .zero
            cameraOn = false
        }
        if peers.isEmpty { pollTask?.cancel(); pollTask = nil }
        connectionPath = pathDescription
    }

    func update(_ info: DeviceInfo) {
        self.info = info
        startFastTouch()
        name = info.name
        rebuildBridge()
        // Rotation changes the window size WebDriverAgent reports.
        if bridgeReady { Task { await refreshWindowSize() } }
    }

    func cameraStatusChanged(_ status: CameraStatus) {
        if let error = status.error { showToast(error, seconds: 8) }
        cameraOn = status.on
        cameraPosition = status.position
        if !status.on {
            cameraDecoder.reset()
            flushLayers(camera: true, removeImage: true)
            cameraSize = .zero
        }
        cameraReplies.resolve(0, status)
    }

    func fileAckReceived(_ ack: FileAck) { fileAcks.resolve(ack.transferId, ack) }

    func cameraCapabilitiesChanged(_ caps: CameraCapabilities) {
        cameraCaps = caps
        cameraOn = caps.on
        cameraPosition = caps.lens.position
        capabilityReplies.resolve(1, caps)
    }

    /// Asks the device for its camera state.
    func requestCameraCapabilities() async throws -> CameraCapabilities {
        try await changeCamera(CameraSettings())
    }

    /// Sends a change (only what the active camera supports) and returns the new state. Problems come back in `error`.
    func changeCamera(_ settings: CameraSettings) async throws -> CameraCapabilities {
        let peer = try await connectedAppPeer()
        var send = settings
        var dropped: [String] = []
        if let caps = cameraCaps { (send, dropped) = settings.filtered(by: caps) }
        peer.send(.json(.cameraSettings, send))
        var caps = try await capabilityReplies.wait(1, timeout: .seconds(10), timeoutError: HubError("The Device Mirroring app on \(name) did not answer. Make sure it is open and up to date."))
        if !dropped.isEmpty { caps.error = ([caps.error].compactMap { $0 } + dropped).joined(separator: " ") }
        return caps
    }

    #if DEBUG
    func attachDemoPeer(_ peer: PeerConnection) { peers[peer.id] = .broadcast }
    func presentDemo(_ frame: DecodedFrame) { present(frame, camera: false) }
    #endif

    private func present(_ frame: DecodedFrame, camera: Bool) {
        for layer in (camera ? cameraLayers : screenLayers).allObjects {
            if layer.sampleBufferRenderer.status == .failed { layer.sampleBufferRenderer.flush() }
            if let sample = H264Decoder.displaySample(for: frame.pixelBuffer) { layer.sampleBufferRenderer.enqueue(sample) }
        }
        let size = frame.uprightSize
        if camera {
            lastCameraFrame = frame.receivedAt
            if !cameraOn { cameraOn = true }
            if cameraSize != size { cameraSize = size }
        } else {
            if let peer = broadcastPeer, let ms = peer.clockSync.latencyMilliseconds(deviceCapture: frame.capturedMicros, macShown: MonoClock.nowMicros()),
               ms > -50, ms < 5000 {
                videoLatency.add(ms)
                latencyByTransport[peer.transport(.screen), default: RollingStats()].add(ms)
                logLatencyIfDue()
            }
            lastScreenFrameAt = Date()
            if stallStage != 0 {
                networkLog.info("\(self.name, privacy: .public): video is back after a stall")
                stallStage = 0
            }
            if screenPaused { screenPaused = false }
            if bridgeImage != nil { bridgeImage = nil } // the stream is live again
            updatePoster(frame)
            if screenSize != size {
                // The picture turned between portrait and landscape: ask for the new interface orientation now
                // (the picture's turn depends on it), not at the next status poll.
                let turned = screenSize != .zero && (screenSize.width > screenSize.height) != (size.width > size.height)
                screenSize = size
                if turned { Task { await self.refreshAfterRotation() } }
            }
            if taggedOrientation != frame.orientation { taggedOrientation = frame.orientation }
        }
    }

    // MARK: Geometry

    /// Window zoom: Mac points per device point (1 = real size, like iPhone Mirroring). Remembered per device.
    /// Saved only from a resize the user made (or the zoom menu items); 1 when nothing sane is saved.
    var zoom: CGFloat = 1 {
        didSet { UserDefaults.standard.set(Double(zoom), forKey: "windowZoom.\(id)") }
    }

    func loadZoom() {
        // "windowZoom" replaces an earlier key that could hold a size the app set itself.
        UserDefaults.standard.removeObject(forKey: "zoom.\(id)")
        let saved = UserDefaults.standard.double(forKey: "windowZoom.\(id)")
        zoom = (0.3...3).contains(saved) ? saved : 1
    }

    /// The device's screen in points, in its current orientation, for sizing the window.
    /// The point size comes from the device (deviceInfo, else the Agent Bridge's window size), because Display Zoom
    /// changes it; the model table is the fallback and the shape check. Never the camera picture.
    var displayPointSize: CGSize {
        var reported: CGSize?
        if let info, info.screenWidthPoints > 0, info.screenHeightPoints > 0 {
            reported = CGSize(width: info.screenWidthPoints, height: info.screenHeightPoints)
        } else if let windowSize, windowSize.width > 0, windowSize.height > 0 {
            reported = CGSize(width: windowSize.width, height: windowSize.height)
        }
        let landscape: Bool? = interfaceOrientation.map(\.isLandscape)
            ?? windowSize.map { $0.width > $0.height }
            ?? (hasScreen && hasScreenPicture ? screenSize.width > screenSize.height : nil)
        if let r = DeviceScreens.windowScreen(model: info?.model ?? "", reported: reported, landscape: landscape) {
            if r.shapeMismatch, !loggedShapeMismatch {
                loggedShapeMismatch = true
                traceInput("window: \(name) reports \(Int(r.points.width))x\(Int(r.points.height)) pt, which does not match the \(info?.model ?? "?") panel shape")
            }
            return r.points
        }
        let fallback = family == .iphone ? CGSize(width: 393, height: 852) : CGSize(width: 834, height: 1210)
        return landscape == true ? CGSize(width: fallback.height, height: fallback.width) : fallback
    }
    @ObservationIgnored private var loggedShapeMismatch = false

    /// iPad screen size in points in the current orientation (what WebDriverAgent uses).
    var deviceSizePoints: CGSize {
        if let windowSize { return CGSize(width: windowSize.width, height: windowSize.height) }
        if let info {
            return CoordinateMapper.orientedDeviceSize(portraitPoints: CGSize(width: info.screenWidthPoints, height: info.screenHeightPoints),
                                                       orientation: screenOrientation)
        }
        return screenSize
    }

    func summary() -> DeviceSummary {
        let pts = deviceSizePoints
        let px = screenSize
        return DeviceSummary(id: id, name: name, model: info?.model ?? family.name, systemVersion: info?.systemVersion ?? "",
                             screenStreaming: hasScreen, cameraStreaming: hasCamera && Date().timeIntervalSince(lastCameraFrame) < 5,
                             screenWidthPoints: pts.width, screenHeightPoints: pts.height,
                             screenWidthPixels: Int(px.width), screenHeightPixels: Int(px.height),
                             orientation: "\(screenOrientation)", agentBridgeURL: bridge?.baseURL.absoluteString, agentBridgeReady: bridgeReady,
                             isLocked: isLocked, iPadAppConnected: isAppConnected, family: family.rawValue,
                             streamCodec: hasScreenPicture ? (screenDecoder.stats.codec == .hevc ? "hevc" : "h264") : nil)
    }

    // MARK: Images

    /// Latest picture for agents: the stream frame, or the Agent Bridge's screenshot when the stream is stale
    /// (ReplayKit can pause while system UI such as the App Switcher is up, or lag behind).
    func screenshotPNG(maxWidth: Int?) async throws -> Screenshot {
        // The stream frame, unless there is none or it is more than 10 s old. ReplayKit sends nothing while the
        // screen does not change, so an old frame is usually still right; WebDriverAgent's screenshot takes seconds
        // and blocks taps behind it.
        let frame = peers.values.contains(.broadcast) ? screenDecoder.latestFrame : nil
        let age = frame.map { Date().timeIntervalSince($0.receivedAt) }
        if let frame, let age, age <= 10 {
            return Screenshot(png: try await encode(frame, maxWidth: maxWidth, format: .png), source: .stream)
        }
        if let bridge = statusBridge, bridgeReady, !isLocked, let raw = try? await bridge.screenshot() {
            let png = await Task.detached { FrameImageEncoder.scaledPNG(raw, maxWidth: maxWidth) }.value
            if let png { return Screenshot(png: png, source: .agentBridge(streamAgeSeconds: age)) }
        }
        if let frame { return Screenshot(png: try await encode(frame, maxWidth: maxWidth, format: .png), source: .stream) }
        if isLocked { wake(); throw HubError.locked }
        throw HubError.noScreenFrame
    }

    /// Something was done on the device (mouse, menu or agent).
    func noteAction() { lastActionAt = Date() }

    /// While sharing: asks for a keyframe until the first frame, and only if no stream frame came for more than 5 s
    /// and no input is queued or running, shows one Agent Bridge screenshot (at most one at a time).
    private func watchStaleStream() {
        staleTask?.cancel()
        staleTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.hasScreen else { return }
                if !self.hasScreenPicture { self.broadcastPeer?.requestKeyframe(channel: .screen) }
                let age = self.screenDecoder.latestFrame.map { Date().timeIntervalSince($0.receivedAt) } ?? .infinity
                guard age > 5, self.inputDepth == 0, !self.bridgeShotInFlight, self.bridgeReady, !self.isLocked,
                      let bridge = self.statusBridge else { continue }
                self.bridgeShotInFlight = true
                let png = try? await bridge.screenshot()
                self.bridgeShotInFlight = false
                // Still stale and still idle? Then show it.
                let stillStale = (self.screenDecoder.latestFrame.map { Date().timeIntervalSince($0.receivedAt) } ?? .infinity) > 5
                if stillStale, self.inputDepth == 0, let png, let image = NSImage(data: png) { self.bridgeImage = image }
            }
        }
    }

    func cameraJPEG(maxWidth: Int?) async throws -> Data {
        guard let frame = cameraDecoder.latestFrame, Date().timeIntervalSince(frame.receivedAt) < 5 else { throw HubError.noCameraFrame }
        return try await encode(frame, maxWidth: maxWidth, format: .jpeg(quality: 0.8))
    }

    private func encode(_ frame: DecodedFrame, maxWidth: Int?, format: FrameImageEncoder.Format) async throws -> Data {
        let encoder = imageEncoder
        let data = await Task.detached(priority: .userInitiated) {
            encoder.encode(frame.pixelBuffer, orientation: frame.orientation, maxWidth: maxWidth, format: format)
        }.value
        guard let data else { throw HubError("Could not encode the image.") }
        return data
    }

    /// PNG of the current frame, synchronously (for drag and drop out of the mirror window).
    func currentFramePNG() -> Data? {
        guard let frame = screenDecoder.latestFrame else { return nil }
        return imageEncoder.encode(frame.pixelBuffer, orientation: frame.orientation, maxWidth: nil, format: .png)
    }

    /// Saves the current frame to ~/Downloads/Device Mirroring and returns the file.
    @discardableResult
    func saveScreenshot() async throws -> URL {
        let png = try await screenshotPNG(maxWidth: nil).png
        let folder = MacFolders.screenshots()
        let stamp = Self.stampFormatter.string(from: Date())
        let url = FileNames.uniqueURL(in: folder, name: "\(name) Screenshot \(stamp).png")
        try png.write(to: url)
        return url
    }

    static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return f
    }()

    // MARK: Agent Bridge

    /// Host used for WebDriverAgent: the typed address, else the iPad's Wi-Fi address, else the connection's address.
    var bridgeHost: String? {
        let typed = bridgeHostOverride.trimmingCharacters(in: .whitespaces)
        if !typed.isEmpty { return typed }
        return info?.wifiAddress ?? remoteHost
    }

    /// Bundle id of the iPad app, to bring it forward. Falls back to this Mac app's prefix + ".MirrorPad".
    var appBundleId: String? {
        if let id = info?.appBundleId, !id.isEmpty { return id }
        guard let mine = Bundle.main.bundleIdentifier, mine.hasSuffix(".MirrorMac") else { return nil }
        return String(mine.dropLast(".MirrorMac".count)) + ".MirrorPad"
    }

    /// Test hook: point the bridge at any URL (used by the demo device).
    func setBridgeURL(_ url: URL) {
        bridge = WDAClient(baseURL: url)
        statusBridge = WDAClient(baseURL: url, timeout: 20)
        bridgeReady = false
        bridgeMessage = "Checking \(url.absoluteString)"
        startPolling()
    }

    private func rebuildBridge() {
        guard let host = bridgeHost, let url = WDAClient.url(host: host) else { return }
        if bridge?.baseURL != url {
            bridge = WDAClient(baseURL: url)
            statusBridge = WDAClient(baseURL: url, timeout: 20)
            bridgeReady = false
            windowSize = nil
            bridgeMessage = "Checking \(url.absoluteString)"
            if isConnected { startPolling() }
        }
    }

    /// Control of the device: touches and buttons through fast touch (CoreDevice HID) when it is ready, everything
    /// else through the Agent Bridge. Throws when neither is set up.
    func agentBridge() throws -> CompositeBridge {
        guard bridge != nil || hid != nil else {
            throw HubError("Control isn't set up for \(name). Install fast touch in Settings, Control, or start the Agent Bridge.")
        }
        return controlBridge
    }

    var controlBridge: CompositeBridge {
        CompositeBridge(wda: bridge, fast: hid, geometry: { [weak self] in
            await MainActor.run {
                guard let self else { return (CGSizeValue(width: 1, height: 1), .portrait) }
                let s = self.displayPointSize
                let o = self.interfaceOrientation ?? (s.width > s.height ? .landscapeRight : .portrait)
                return (CGSizeValue(width: s.width, height: s.height), o)
            }
        })
    }

    // MARK: Fast touch (CoreDevice HID)

    @ObservationIgnored private(set) var hid: HIDHelper?
    var fastTouchStatus = "Not set up"
    var fastTouchReady = false
    var hardwareUDID: String?
    @ObservationIgnored private var fastTouchStarting = false

    // MARK: Live touch (the finger follows the mouse)

    /// True when mouse input can stream as live touches (fast touch ready). Otherwise the window classifies clicks,
    /// holds and drags after the mouse is released and sends them through the Agent Bridge.
    var liveTouchAvailable: Bool { fastTouchReady && hid != nil }
    @ObservationIgnored private var liveTouchId = 0
    @ObservationIgnored private var liveDownAt: Date?

    /// Sends live touch events (device points) to the helper at once, without waiting for anything.
    func liveTouch(_ events: [LiveTouchEvent]) {
        guard let hid, !events.isEmpty else { return }
        let s = displayPointSize
        let size = CGSizeValue(width: s.width, height: s.height)
        let orientation = interfaceOrientation ?? (s.width > s.height ? .landscapeRight : .portrait)
        for e in events {
            if case .down = e { liveTouchId += 1; liveDownAt = Date(); lastInputAt = Date() }
            if let body = LiveTouchWire.body(e, touch: liveTouchId, size: size, orientation: orientation) { hid.stream(body) }
            if case .up = e, let at = liveDownAt {
                traceInput("live touch \(liveTouchId) up after \(Int(Date().timeIntervalSince(at) * 1000)) ms via fast touch")
                liveDownAt = nil
                noteAction()
            }
        }
    }

    /// Windows of this device that are key: while one is, the helper is pinged every 5 s so a half-dead tunnel is found
    /// before the next gesture.
    @ObservationIgnored private var keyWindows = 0
    @ObservationIgnored private var pingTask: Task<Void, Never>?

    func windowKeyChanged(_ isKey: Bool) {
        keyWindows = max(0, keyWindows + (isKey ? 1 : -1))
        if keyWindows > 0, pingTask == nil {
            pingTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let hid = await MainActor.run(body: { self?.hid }) else { return }
                    await hid.checkAlive()
                    try? await Task.sleep(for: .seconds(5))
                }
            }
        } else if keyWindows == 0 {
            pingTask?.cancel()
            pingTask = nil
        }
    }

    /// Finds the device's UDID with devicectl and starts its fast-touch helper (once).
    func startFastTouch(force: Bool = false) {
        guard force || (hid == nil && !fastTouchStarting), let model = info?.model else { return }
        guard HIDHelperInstall.isInstalled else { fastTouchStatus = "Fast touch is not installed"; return }
        fastTouchStarting = true
        hid?.stop()
        hid = nil
        fastTouchStatus = "Looking for \(name)"
        Task { [weak self] in
            guard let self else { return }
            defer { self.fastTouchStarting = false }
            guard let udid = await DeviceDirectory.udid(model: model, name: self.name) else {
                self.fastTouchStatus = "This Mac can't see \(self.name) as a developer device. Turn on Developer Mode and connect it to this Mac once with a cable."
                return
            }
            self.hardwareUDID = udid
            let helper = HIDHelper(udid: udid, deviceName: self.name)
            helper.onStatus = { [weak self] text, ready in
                Task { @MainActor in self?.fastTouchStatus = text; self?.fastTouchReady = ready }
            }
            self.hid = helper
            helper.start()
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // Never in front of input: skip while input runs, and poll less while the user is clicking.
                if self.inputDepth == 0 { await self.checkBridge() }
                let busy = Date().timeIntervalSince(self.lastInputAt) < 30
                try? await Task.sleep(for: .seconds(busy ? 10 : 5))
            }
        }
    }

    func checkBridge() async {
        guard let bridge = statusBridge else { bridgeReady = false; bridgeMessage = "No address for the Agent Bridge"; return }
        do {
            _ = try await bridge.status()
            let wasReady = bridgeReady
            if !bridgeReady { bridgeReady = true; await refreshWindowSize() }
            if let o = try? await bridge.orientation(), o != interfaceOrientation {
                interfaceOrientation = o
                await refreshWindowSize() // rotation: the window size swaps
            }
            let locked = (try? await bridge.isLocked()) ?? false
            let wasLocked = isLocked
            isLocked = locked
            if locked != wasLocked { networkLog.info("\(self.name, privacy: .public) is \(locked ? "locked" : "unlocked", privacy: .public) (Agent Bridge)") }
            bridgeMessage = locked ? HubError.locked.message : "Agent Bridge ready"
            if !wasReady { maybeAutoStart(reason: "the Agent Bridge is ready") }
            if wasLocked && !locked { maybeAutoStart(reason: "the device was unlocked") }
        } catch {
            bridgeReady = false
            bridgeMessage = "Agent Bridge not reachable at \(bridge.baseURL.absoluteString)"
        }
    }

    private func refreshWindowSize() async {
        guard let bridge = statusBridge else { return }
        windowSize = try? await bridge.windowSize()
    }

    /// Wakes the screen at most every 10 s. Never types a passcode.
    private func wake() {
        guard let bridge, Date().timeIntervalSince(lastWake) > 10 else { return }
        lastWake = Date()
        Task { try? await bridge.unlock() }
    }

    /// Runs mirror-window actions one after another, in order.
    func perform(_ label: String, _ action: @escaping @Sendable (any AgentBridge) async throws -> Void) {
        guard bridge != nil || hid != nil else {
            traceInput("\(label) ignored: no control set up")
            showToast("Control isn't set up. See Settings, Control.")
            return
        }
        if !fastTouchReady, !bridgeReady { showToast("Connecting to \(name)") }
        let bridge = controlBridge
        traceInput("dispatch \(label)")
        let previous = actionTask
        let queued = Date()
        inputDepth += 1
        lastInputAt = queued
        bridgeImage = nil // input wins over a stale picture
        actionTask = Task { [weak self] in
            await previous?.value
            defer { self?.inputDepth -= 1 }
            do {
                try await action(bridge)
                let ms = Int(Date().timeIntervalSince(queued) * 1000)
                traceInput("\(label) done in \(ms) ms via \(await bridge.inputPathName()) (click to reply)")
                self?.lastInputMilliseconds = ms
                self?.noteAction()
            } catch {
                traceInput("\(label) failed: \(error.localizedDescription)")
                self?.showToast(FriendlyError.text(for: error, device: self?.family.name ?? "device", context: label))
            }
        }
    }

    /// Mouse and keyboard input through the device's input backend, on the same ordered queue as other actions.
    func input(_ label: String, _ action: @escaping @Sendable (any AgentBridge) async throws -> Void) {
        perform(label) { try await action($0) }
    }

    /// Home Screen, App Switcher, Control Center... (gestures computed from the current window size).
    func system(_ action: SystemAction) {
        let family = self.family
        perform(action.title) { bridge in
            let message = try await SystemGestures.perform(action, bridge: bridge, family: family, tuning: Self.gestureTuning())
            if message.contains("did not") { await MainActor.run { self.showToast(message) } }
        }
    }

    /// Quick gesture timings for fast touch; defaults, or overrides for tuning on a device
    /// (`defaults write <bundle id> DMSwitcherStop 0.6`, DMSwitcherMoveMs, DMSwitcherHoldMs, DMEdgeSwipeMs, DMHomeSettleMs).
    nonisolated static func gestureTuning() -> FastGestureTuning {
        let d = UserDefaults.standard
        func int(_ k: String) -> Int? { d.object(forKey: k) == nil ? nil : d.integer(forKey: k) }
        return FastGestureTuning(switcherStop: d.object(forKey: "DMSwitcherStop") == nil ? nil : d.double(forKey: "DMSwitcherStop"),
                                 switcherMoveMs: int("DMSwitcherMoveMs"), switcherHoldMs: int("DMSwitcherHoldMs"),
                                 edgeSwipeMs: int("DMEdgeSwipeMs"), homeSettleMs: int("DMHomeSettleMs"))
    }

    /// Keyboard input from the mirror window, sent in small batches.
    func type(_ text: String) {
        pendingText += text
        textTask?.cancel()
        textTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled, !self.pendingText.isEmpty else { return }
            let chunk = self.pendingText
            self.pendingText = ""
            self.input("Typing") { try await $0.typeText(chunk) }
        }
    }

    // MARK: Screen sharing

    private func maybeAutoStart(reason: String) {
        guard autoStartSharing, !userStoppedSharing, !hasScreen, !isStartingShare, !isLocked, bridgeReady, isAppConnected,
              Date().timeIntervalSince(lastAutoStart) > 20 else { return }
        lastAutoStart = Date()
        agentLog.info("auto-starting screen sharing because \(reason, privacy: .public)")
        Task { _ = try? await startScreenShare() }
    }

    func startScreenShare() async throws -> String {
        if hasScreen { return "The screen is already shared." }
        guard !isStartingShare else { throw HubError("Screen sharing is already starting. Wait a few seconds, then take a screenshot.") }
        let bridge = try agentBridge()
        guard bridgeReady else { throw HubError("The Agent Bridge isn't running for this \(family.name), so the Mac can't start sharing. Or tap Share Screen in Device Mirroring on the \(family.name).") }
        guard let bundle = appBundleId else { throw HubError("The app's bundle id is unknown. Open Device Mirroring on \(name) once.") }
        isStartingShare = true
        userStoppedSharing = false
        shareMessage = "Starting sharing"
        defer { isStartingShare = false }
        let automation = ScreenShareAutomation(bridge: bridge, appBundleId: bundle, isStreaming: { [weak self] in
            await MainActor.run { self?.hasScreen ?? false }
        })
        do {
            // Never leave "Starting" up: give the whole flow 45 s.
            let message = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask { try await automation.start() }
                group.addTask {
                    try await Task.sleep(for: .seconds(45))
                    throw HubError("Starting sharing took too long. Take a screenshot to see the device, or tap Start Sharing on it.")
                }
                let first = try await group.next()!
                group.cancelAll()
                return first
            }
            shareMessage = nil
            return message
        } catch {
            shareMessage = FriendlyError.text(for: error, device: family.name, context: "start sharing")
            throw error
        }
    }

    func stopScreenShare() async throws -> String {
        guard let peer = broadcastPeer else { return "The screen is not being shared." }
        userStoppedSharing = true
        peer.send(.json(.stopBroadcast, Goodbye(reason: "Sharing was stopped from the Mac.")))
        for _ in 0..<30 where broadcastPeer != nil { try? await Task.sleep(for: .milliseconds(100)) }
        return broadcastPeer == nil ? "Screen sharing stopped." : "Asked \(name) to stop sharing."
    }

    // MARK: iPad app (camera, files)

    /// The app connection, bringing the iPad app forward with the Agent Bridge if needed.
    private func connectedAppPeer() async throws -> PeerConnection {
        if let appPeer { return appPeer }
        guard let bridge, bridgeReady, let bundle = appBundleId, !isLocked else {
            throw isLocked ? HubError.locked : HubError.appNotConnected
        }
        try await bridge.activateApp(bundleId: bundle)
        for _ in 0..<50 {
            if let appPeer { return appPeer }
            try? await Task.sleep(for: .milliseconds(200))
        }
        throw HubError.appNotConnected
    }

    func setCamera(on: Bool, position: CameraPosition?) async throws -> String {
        if !on, !isAppConnected { cameraOn = false; return "The camera is off." }
        let peer = try await connectedAppPeer()
        peer.send(.json(.cameraCommand, CameraCommand(on: on, position: position)))
        let status = try await cameraReplies.wait(0, timeout: .seconds(8), timeoutError: HubError("The Device Mirroring app on \(name) did not answer. Make sure it is open and up to date."))
        if let error = status.error { throw HubError(error) }
        return status.on ? "The \(status.position.rawValue) camera is on. Use camera_frame to see it." : "The camera is off."
    }

    /// Sends a file to the iPad app and waits until it is saved.
    func sendFile(at url: URL, name: String? = nil) async throws -> String {
        let peer = try await connectedAppPeer()
        let transferId = nextTransferId
        nextTransferId &+= 1
        let display = name ?? url.lastPathComponent
        let item = TransferItem(id: "out-\(transferId)", name: display, direction: .toIPad, progress: 0, status: "Sending", done: false)
        transfers.insert(item, at: 0)
        if transfers.count > 20 { transfers.removeLast(transfers.count - 20) }
        do {
            try await FileSender.send(fileAt: url, name: display, transferId: transferId, send: { try await peer.sendAsync($0) },
                                      progress: { [weak self] sent, total in
                                          let p = total > 0 ? Double(sent) / Double(total) : 1
                                          Task { @MainActor in self?.updateTransfer("out-\(transferId)", progress: p) }
                                      })
            let ack = try await fileAcks.wait(transferId, timeout: .seconds(120), timeoutError: HubError("\(self.name) did not confirm \(display)."))
            guard ack.ok else { throw HubError(ack.error ?? "\(self.name) could not save \(display).") }
            finishTransfer("out-\(transferId)", status: "Saved on \(self.name)")
            return "Sent \(display) to \(self.name). It is in Files, On My \(family.name), Device Mirroring, Received, as \(ack.savedName ?? display)."
        } catch {
            finishTransfer("out-\(transferId)", status: FriendlyError.text(for: error, device: family.name, context: "send file"))
            throw error
        }
    }

    func updateTransfer(_ id: String, progress: Double) {
        guard let i = transfers.firstIndex(where: { $0.id == id }) else { return }
        transfers[i].progress = progress
    }

    func finishTransfer(_ id: String, status: String) {
        guard let i = transfers.firstIndex(where: { $0.id == id }) else { return }
        transfers[i].done = true
        transfers[i].status = status
        if status.hasPrefix("Saved") { transfers[i].progress = 1 }
    }

    func incomingTransfer(_ id: String, name: String) {
        transfers.insert(TransferItem(id: id, name: name, direction: .fromIPad, progress: 0, status: "Receiving", done: false), at: 0)
        if transfers.count > 20 { transfers.removeLast(transfers.count - 20) }
    }

    // MARK: Clipboard

    func sendMacClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            showToast("The Mac clipboard has no text.")
            return
        }
        guard let bridge = statusBridge else { showToast("Agent Bridge not set up"); return }
        Task { [weak self] in
            do { try await bridge.setClipboard(text); self?.showToast("Sent the Mac clipboard to \(self?.name ?? "the device")") }
            catch { self?.showToast(FriendlyError.text(for: error, context: "set clipboard")) }
        }
    }

    func copyIPadClipboard() {
        guard let bridge = statusBridge else { showToast("Agent Bridge not set up"); return }
        Task { [weak self] in
            do {
                let text = try await bridge.getClipboard()
                // Keep the Mac clipboard as it is when there is nothing to copy.
                guard !text.isEmpty else { self?.showToast("The \(self?.family.name ?? "device") clipboard has no text"); return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                self?.showToast("Copied the \(self?.family.name ?? "device") clipboard")
            } catch { self?.showToast(FriendlyError.text(for: error, context: "get clipboard")) }
        }
    }
}

/// Folders the Mac app writes to.
enum MacFolders {
    /// ~/Downloads/Device Mirroring (the app has the Downloads entitlement).
    /// The Mac's own screenshot folder (where ⌘⇧3 saves): `defaults read com.apple.screencapture location`,
    /// else the Desktop.
    static func screenshots() -> URL {
        var home = FileManager.default.homeDirectoryForCurrentUser.path
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { home = String(cString: dir) }
        if let raw = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location"), !raw.isEmpty {
            let path = raw.hasPrefix("~") ? home + raw.dropFirst() : raw
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue { return URL(fileURLWithPath: path, isDirectory: true) }
        }
        return URL(fileURLWithPath: home).appendingPathComponent("Desktop", isDirectory: true)
    }

    static func received() throws -> URL {
        var home = FileManager.default.homeDirectoryForCurrentUser.path
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { home = String(cString: dir) } // the real home, not the sandbox container
        let url = URL(fileURLWithPath: home).appendingPathComponent("Downloads/Device Mirroring", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

#if DEBUG
import CoreVideo

extension DeviceController {
    /// Demo device: fake broadcast peer, generated frames, bridge at `bridgeURL`.
    func attachDemo(bridgeURL: URL) {
        let fake = PeerConnection(NWConnectionStub.make())
        attachDemoPeer(fake)
        setBridgeURL(bridgeURL)
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        CVPixelBufferCreate(nil, 1918, 1322, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard let buffer = pb else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            let row = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<1322 {
                let p = base.advanced(by: y * row).assumingMemoryBound(to: UInt8.self)
                for x in 0..<1918 { p[x * 4] = UInt8(x % 256); p[x * 4 + 1] = UInt8(y % 256); p[x * 4 + 2] = 90; p[x * 4 + 3] = 255 }
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let frame = DecodedFrame(pixelBuffer: buffer, orientation: .up, receivedAt: Date())
        Task { @MainActor [weak self] in
            while let self, self.isConnected {
                self.presentDemo(frame)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}

enum NWConnectionStub {
    static func make() -> NWConnection { NWConnection(host: "127.0.0.1", port: 9, using: .tcp) }
}
#endif
