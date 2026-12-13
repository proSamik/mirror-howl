import AppKit
import AVFoundation
import Foundation
import Network
import Observation
import os
import MirrorHowlKit

let inputLog = Logger(subsystem: "MirrorHowl", category: "input")

/// Input trace: unified log (Console, subsystem MirrorHowl, category input) and, in Debug builds, stderr.
func traceInput(_ message: String) {
    inputLog.info("\(message, privacy: .public)")
    #if DEBUG
    FileHandle.standardError.write(Data("[input] \(message)\n".utf8))
    #endif
}
let agentLog = Logger(subsystem: "MirrorHowl", category: "agent")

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

/// One device: its screen and camera streams, its info, and its control (fast touch and its CoreDevice services).
@MainActor
@Observable
final class DeviceController: Identifiable {
    let id: String
    /// The name people see: the device's own, or the one given on the Mac, told apart from other devices with the
    /// same name (MacModel.refreshNames).
    var name: String
    /// The device's own name (CoreDevice finds the device by it).
    private(set) var reportedName: String
    /// The device's name or model changed: MacModel tells same-named devices apart again.
    @ObservationIgnored var onIdentityChange: (() -> Void)?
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
    /// change, so this does not wait for a frame (a CoreDevice screenshot fills in until the first one).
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
    /// Camera latency to the Mac (arrived, decoded, queued for Mirror Howl Camera), logged every 5 s.
    @ObservationIgnored let cameraLatency = CameraLatencyProbe()
    @ObservationIgnored let screenDecoder = H264Decoder()
    /// Decoded screen pictures for a Demo recording (set while one runs), on the decoding thread.
    @ObservationIgnored let screenTap = FrameTap()
    /// Recording this device's screen (Record button, ⇧⌘R, start_recording).
    let recording = DeviceRecording()
    /// The device's sound played live on the Mac (the speaker button, set_device_sound).
    let sound: DeviceSound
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

    // Control
    /// From SpringBoard's lock state.
    var isLocked = false
    /// The front interface's orientation, from SpringBoard. The broadcast buffer's own orientation is not reliable for
    /// this (iPadOS 27 sends it already rotated, marked "up").
    var interfaceOrientation: MirrorHowlKit.InterfaceOrientation?
    /// The interface orientation to draw the frame for: SpringBoard's, else a guess from the screen's shape.
    var shownInterface: MirrorHowlKit.InterfaceOrientation {
        if let o = interfaceOrientation { return o }
        let s = hasScreenPicture ? screenSize : displayPointSize
        return s.width > s.height ? .landscapeRight : .portrait
    }
    /// The device app is in front (it says so when that changes).
    var appInFront = false
    /// Inputs queued or running (Debug overlay; stale-picture checks wait for 0).
    private(set) var inputDepth = 0
    @ObservationIgnored private var lastInputAt = Date.distantPast
    @ObservationIgnored private var stillShotInFlight = false
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var actionTask: Task<Void, Never>?
    @ObservationIgnored private var pendingText = ""
    @ObservationIgnored private var textTask: Task<Void, Never>?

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
    /// ⌃⌘C: the screen and the camera take turns in the window.
    func toggleScreenCamera() {
        if mainView == .camera, hasCamera { mainView = .screen } else { showCamera() }
    }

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
    func rotate(to target: MirrorHowlKit.InterfaceOrientation?) {
        perform("Rotate") { [weak self] control in
            let outcome = try await control.rotate(to: target)
            await MainActor.run {
                guard let self else { return }
                switch outcome {
                // Android's frames are upright and its new deviceInfo says how it is held: nothing to set.
                case .rotated(let o): if self.family != .android { self.interfaceOrientation = o }
                case .unchanged: break
                case .rotationLocked: self.showToast(outcome.message, seconds: 8, action: .openControlCenter)
                case .appDoesNotRotate: self.showToast(outcome.message)
                case .deviceDidNotTurn: self.showToast(outcome.message(device: self.family.name), seconds: 8)
                }
            }
        }
    }

    /// Asks SpringBoard how the screen is turned now.
    private func refreshOrientation() async {
        guard fastTouchReady, let services, let o = try? await services.interfaceOrientation(), o != interfaceOrientation else { return }
        interfaceOrientation = o
    }

    /// Every 5 s: "video latency p50 X ms p95 Y ms, path, codec, size, Mbps" (Console, MirrorHowl, network).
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
        if let jpeg = imageEncoder.encode(frame.pixelBuffer, orientation: upright(frame), maxWidth: 240, format: .jpeg(quality: 0.6)) {
            posterImage = NSImage(data: jpeg)
        }
    }

    /// Shown over the stream while the stream is stale (a CoreDevice screenshot).
    var stillImage: NSImage?
    @ObservationIgnored private var lastActionAt: Date?
    @ObservationIgnored private var staleTask: Task<Void, Never>?

    // Sharing automation
    var isStartingShare = false
    var shareMessage: String?
    /// Set by MacModel from the "Start sharing when a device first connects" setting.
    @ObservationIgnored var autoStartSharing = true
    /// When the device app last said its broadcast is running (nil: not running, or an older app that does not say).
    @ObservationIgnored private var deviceSaysSharing: Date?
    /// Automatic Start Sharing: once per Mac app session, never after the person stopped sharing (remembered).
    @ObservationIgnored private lazy var autoShare = AutoShareRule(userStopped: UserDefaults.standard.bool(forKey: Self.userStoppedKey(id)))
    static func userStoppedKey(_ id: String) -> String { "userStoppedSharing.\(id)" }

    private func updateAutoShare(_ change: (inout AutoShareRule) -> Void) {
        let before = autoShare.userStopped
        change(&autoShare)
        guard autoShare.userStopped != before else { return }
        UserDefaults.standard.set(autoShare.userStopped, forKey: Self.userStoppedKey(id))
        agentLog.info("\(self.name, privacy: .public): \(self.autoShare.userStopped ? "sharing stopped by the person: no automatic start" : "sharing started again", privacy: .public)")
    }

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
        self.reportedName = name
        sound = DeviceSound(deviceId: id)
        // Show only the newest frame: if the main thread is behind, older waiting frames are dropped.
        let screenSlot = screenSlot, cameraSlot = cameraSlot
        let screenTap = screenTap
        recording.device = self
        sound.device = self
        screenDecoder.onDecoded = { [weak self] frame in
            screenTap.handler?(frame) // a Demo recording, on the decoding thread
            guard screenSlot.put(frame) else { return } // a present is already scheduled; it will take this one
            DispatchQueue.main.async { MainActor.assumeIsolated { if let f = screenSlot.take() { self?.present(f, camera: false) } } }
        }
        let tap = cameraTap
        let analyzer = analyzer
        let latency = cameraLatency
        latency.deviceName = name
        cameraDecoder.onAccepted = { frame, _ in latency.note(.arrived, capturedMicros: frame.ptsMicroseconds) }
        analyzer.onResult = { [weak self] r in
            DispatchQueue.main.async { MainActor.assumeIsolated {
                guard let self else { return }
                self.histogram = r.histogram
                self.analysisOverlay = (self.cameraTools.zebra || self.cameraTools.peaking) ? r.overlay : nil
            } }
        }
        cameraDecoder.onDecoded = { [weak self] frame in
            latency.note(.decoded, capturedMicros: frame.capturedMicros,
                         size: CGSize(width: CVPixelBufferGetWidth(frame.pixelBuffer), height: CVPixelBufferGetHeight(frame.pixelBuffer)))
            tap.handler?(frame) // on the decoding thread, straight to the Mac camera
            analyzer.submit(frame)
            guard cameraSlot.put(frame) else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { if let f = cameraSlot.take() { self?.present(f, camera: true) } } }
        }
    }

    /// The app or the broadcast is connected (a share extension sending files alone does not count).
    var isConnected: Bool { peers.values.contains { $0 != .share } }

    func attach(_ peer: PeerConnection, role: PeerRole) {
        peers[peer.id] = role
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
            // Mid-stream (the Mac relaunched): ask for config and a keyframe right away, and show a CoreDevice
            // screenshot until the first frame arrives.
            peer.requestKeyframe(channel: .screen)
            if !switching { watchStaleStream(); lastScreenFrameAt = Date(); stallStage = 0 }
            if !switching { recording.broadcastAttached() }
            sound.broadcastAttached() // every new connection starts with sound off, even a path switch
            updateAutoShare { $0.sharingConnected() }
            shareMessage = nil
            startStallDetector()
        case .app:
            switching = appPeer != nil
            appPeer = peer
            cameraLatency.use(peer)
            peer.requestKeyframe(channel: .camera)
            // Android control goes over this connection (unused for iPhone and iPad).
            android.send = { [weak peer] frame in peer?.send(frame) }
        case .share:
            // Files only, beside the app's own connection: nothing else changes.
            return
        }
        connectionPath = peer.pathDescription
        networkLog.info("\(self.name, privacy: .public) \(role.rawValue, privacy: .public) \(switching ? "switched to" : "connected over", privacy: .public) \(peer.pathDescription, privacy: .public)")
        startPolling()
        if role == .app, !switching { maybeAutoStart(reason: "the app connected") }
    }

    // MARK: Paused sharing, extension memory and stalls

    /// ReplayKit paused the broadcast (the device locked): the window says so instead of showing a frozen picture.
    var screenPaused = false
    @ObservationIgnored var extensionMemoryMB: Int?
    @ObservationIgnored private var lastMemoryLog = Date.distantPast
    @ObservationIgnored var extensionPeakMB: Int?
    @ObservationIgnored var reofferUDP: ((PeerConnection) -> Void)?
    /// The first screen picture of a sharing session arrived: MacModel opens the window of a device it just paired or
    /// that the person started sharing from the device list or the menu.
    @ObservationIgnored var onSharingStarted: (() -> Void)?
    @ObservationIgnored private var lastScreenFrameAt = Date()
    @ObservationIgnored private var stallTask: Task<Void, Never>?
    @ObservationIgnored private var stallStage = 0
    /// No picture after an input: the window dims the last frame and says "Reconnecting" until one arrives.
    var isReconnecting = false
    @ObservationIgnored private var stallKeyframeAt = Date.distantPast

    func extensionStatusChanged(_ status: ExtensionStatus) {
        if let m = status.memoryMB { extensionMemoryMB = m }
        if let p = status.peakMB { extensionPeakMB = p }
        // Once a minute in the log: the extension is killed near 50 MB.
        if status.memoryMB != nil, Date().timeIntervalSince(lastMemoryLog) > 60 {
            lastMemoryLog = Date()
            let sound = status.soundIn.map { ", sound runs in \($0) out \(status.soundOut ?? 0), oldest \(status.soundAgeMs ?? -1) ms" } ?? ""
            networkLog.info("\(self.name, privacy: .public): broadcast extension memory \(self.extensionMemoryMB ?? 0) MB, peak \(self.extensionPeakMB ?? 0) MB\(sound, privacy: .public)")
        }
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
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, self.broadcastPeer != nil else { self?.stallTask = nil; return }
                self.checkStall()
            }
        }
    }

    private func checkStall() {
        guard let peer = broadcastPeer, !screenPaused, !isLocked else { stallStage = 0; return }
        let now = Date()
        let age = now.timeIntervalSince(lastScreenFrameAt)
        // A changing screen sends frames, a still one a sharp refresh 0.25 s after the last: 1 s with nothing after an
        // input is a stall.
        let afterInput = lastInputAt > lastScreenFrameAt && now.timeIntervalSince(lastInputAt) > 1
        switch stallStage {
        case 0:
            // A still Android screen may send no frame for many seconds (no refresh on every phone): not a stall.
            guard afterInput || (age > 10 && family.isApple) else { return }
            stallStage = afterInput ? 1 : 3
            stallKeyframeAt = now
            logStall(peer, age: age, step: afterInput ? "no frame 1 s after input, asking for a keyframe" : "no frame for 10 s, asking for a keyframe")
            peer.requestKeyframe(channel: .screen, minInterval: 0)
            if afterInput { isReconnecting = true }
        case 1:
            guard now.timeIntervalSince(stallKeyframeAt) >= 1, lastScreenFrameAt < stallKeyframeAt else { return }
            stallStage = 2
            logStall(peer, age: age, step: "still no frame, offering UDP again (TCP meanwhile)")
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
            sound.broadcastDetached()
            let wasPaused = screenPaused
            screenPaused = false
            updateAutoShare { $0.sharingEnded(saidGoodbye: peer.saidGoodbye, paused: wasPaused, locked: isLocked) }
            if !peer.saidGoodbye {
                // Crashed, killed (memory) or the network dropped: say so and offer Start Sharing, not a frozen picture.
                networkLog.error("\(self.name, privacy: .public): screen sharing ended without goodbye (extension memory \(self.extensionMemoryMB.map(String.init) ?? "?", privacy: .public) MB, peak \(self.extensionPeakMB.map(String.init) ?? "?", privacy: .public) MB)")
                // Not started again from here: a broadcast that is still running reconnects by itself, and a new
                // start is the person's call (Start Sharing).
                shareMessage = "Screen sharing stopped on the \(family.name)."
            }
        }
        if role == .app, appPeer === peer {
            appPeer = nil
            cameraLatency.use(nil)
            android.send = nil
            android.failAll(HubError("The Mirror Howl app on \(name) disconnected."))
            appInFront = false
            fileAcks.failAll(HubError("The Mirror Howl app on \(name) disconnected."))
            cameraReplies.failAll(HubError("The Mirror Howl app on \(name) disconnected."))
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
        reportedName = info.name
        // The device list shows the right symbol and name before the device connects next time.
        UserDefaults.standard.set(info.family.rawValue, forKey: MacModel.familyKey(id))
        UserDefaults.standard.set(info.model, forKey: MacModel.modelKey(id))
        onIdentityChange?()
    }

    func appStateChanged(_ state: AppState) {
        appInFront = state.inFront
        if let v = state.volume { sound.deviceVolumeReported(v) }
        // The sheet belongs to the app in front: once the app is not, its last report says nothing about the screen.
        if !state.inFront { sheetFrame = nil }
        if let sharing = state.sharing { deviceSaysSharing = sharing ? Date() : nil }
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
        var caps = try await capabilityReplies.wait(1, timeout: .seconds(10), timeoutError: HubError("The Mirror Howl app on \(name) did not answer. Make sure it is open and up to date."))
        if !dropped.isEmpty { caps.error = ([caps.error].compactMap { $0 } + dropped).joined(separator: " ") }
        return caps
    }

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
            if !frame.isRefresh, let peer = broadcastPeer,
               let ms = peer.clockSync.latencyMilliseconds(deviceCapture: frame.capturedMicros, macShown: MonoClock.nowMicros()),
               ms > -50, ms < 5000 {
                videoLatency.add(ms)
                latencyByTransport[peer.transport(.screen), default: RollingStats()].add(ms)
                logLatencyIfDue()
            }
            lastScreenFrameAt = Date()
            if stallStage != 0 {
                networkLog.info("\(self.name, privacy: .public): video is back after a stall (\(Int(Date().timeIntervalSince(self.stallKeyframeAt) * 1000)) ms after the keyframe request)")
                stallStage = 0
            }
            if isReconnecting { isReconnecting = false }
            if screenPaused { screenPaused = false }
            if stillImage != nil { stillImage = nil } // the stream is live again
            updatePoster(frame)
            if screenSize != size {
                // The picture turned between portrait and landscape: ask for the new interface orientation now
                // (the picture's turn depends on it), not at the next status poll.
                let turned = screenSize != .zero && (screenSize.width > screenSize.height) != (size.width > size.height)
                let first = screenSize == .zero
                screenSize = size
                if first { onSharingStarted?() }
                android.screenSize = CGSizeValue(width: deviceSizePoints.width, height: deviceSizePoints.height)
                if turned { Task { await self.refreshOrientation() } }
            }
            if taggedOrientation != frame.orientation { taggedOrientation = frame.orientation }
            recording.presented()
            #if DEBUG
            FlashProbe.check(frame, device: self)
            #endif
        }
    }

    // MARK: Recording

    /// A keyframe on the screen channel now (a Clean recording starts at one).
    func requestScreenKeyframe() { broadcastPeer?.requestKeyframe(channel: .screen, minInterval: 0) }

    /// Sends to the broadcast connection (sound on or off for a recording).
    func sendToBroadcast(_ frame: Frame) { broadcastPeer?.send(frame) }

    /// The broadcast can send the device's sound (newer apps say so in their hello).
    var broadcastSendsSound: Bool { broadcastPeer?.features.contains(MirrorProtocol.featureDeviceAudio) ?? false }

    /// The device's clock minus the Mac's (µs), from the broadcast's clock sync; nil before the first ping.
    var deviceClockOffset: Int64? { broadcastPeer?.clockSync.offset }

    /// How late a moment on the device's clock is at a time on the Mac's (ms), through the broadcast's clock sync.
    func deviceToMacMilliseconds(deviceMicros: UInt64, macMicros: UInt64) -> Double? {
        broadcastPeer?.clockSync.latencyMilliseconds(deviceCapture: deviceMicros, macShown: macMicros)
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
    /// The point size comes from the device (deviceInfo), because Display Zoom changes it; the model table is the
    /// fallback and the shape check. Never the camera picture.
    var displayPointSize: CGSize {
        var reported: CGSize?
        if let info, info.screenWidthPoints > 0, info.screenHeightPoints > 0 {
            reported = CGSize(width: info.screenWidthPoints, height: info.screenHeightPoints)
        }
        let landscape: Bool? = interfaceOrientation.map(\.isLandscape)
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

    /// Screen size in points in the current orientation, as the device reports it: what input and agents use.
    var deviceSizePoints: CGSize {
        guard let info, info.screenWidthPoints > 0, info.screenHeightPoints > 0 else { return displayPointSize }
        let short = min(info.screenWidthPoints, info.screenHeightPoints), long = max(info.screenWidthPoints, info.screenHeightPoints)
        let landscape = interfaceOrientation?.isLandscape ?? (hasScreenPicture && screenSize.width > screenSize.height)
        return landscape ? CGSize(width: long, height: short) : CGSize(width: short, height: long)
    }

    func summary() -> DeviceSummary {
        let pts = deviceSizePoints
        let px = screenSize
        var summary = DeviceSummary(id: id, name: name, model: info?.model ?? family.name, systemVersion: info?.systemVersion ?? "",
                             screenStreaming: hasScreen, cameraStreaming: hasCamera && Date().timeIntervalSince(lastCameraFrame) < 5,
                             screenWidthPoints: pts.width, screenHeightPoints: pts.height,
                             screenWidthPixels: Int(px.width), screenHeightPixels: Int(px.height),
                             orientation: "\(screenOrientation)", controlReady: fastTouchReady,
                             inputPath: !family.isApple ? (android.controlOn ? "accessibility" : "accessibility (off on the phone)")
                                 : fastTouchReady ? "fast touch (CoreDevice)" : "not set up",
                             isLocked: isLocked, iPadAppConnected: isAppConnected, family: family.rawValue,
                             streamCodec: hasScreenPicture ? (screenDecoder.stats.codec == .hevc ? "hevc" : "h264") : nil)
        summary.sound = sound.info
        return summary
    }

    // MARK: Images

    /// Latest picture for agents: the stream frame, or a CoreDevice screenshot when there is no stream or it is old.
    func screenshotPNG(maxWidth: Int?) async throws -> Screenshot {
        // The stream frame, unless there is none or it is more than 10 s old. ReplayKit sends nothing while the
        // screen does not change, so an old frame is usually still right; a CoreDevice screenshot takes 0.3 s on the
        // iPad and seconds on an iPhone (a photo wallpaper makes a big PNG).
        let frame = peers.values.contains(.broadcast) ? screenDecoder.latestFrame : nil
        let age = frame.map { Date().timeIntervalSince($0.receivedAt) }
        if let frame, let age, age <= 10 {
            return Screenshot(png: try await encode(frame, orientation: upright(frame), maxWidth: maxWidth, format: .png), source: .stream)
        }
        if fastTouchReady, !isLocked, let services, let raw = try? await services.screenshotPNG() {
            let png = await Task.detached { FrameImageEncoder.scaledPNG(raw, maxWidth: maxWidth) }.value
            if let png { return Screenshot(png: png, source: .device(streamAgeSeconds: age)) }
        }
        if let frame { return Screenshot(png: try await encode(frame, orientation: upright(frame), maxWidth: maxWidth, format: .png), source: .stream) }
        if isLocked { throw HubError.locked }
        throw HubError.noScreenFrame
    }

    /// Something was done on the device (mouse, menu or agent).
    func noteAction() { lastActionAt = Date() }

    /// While sharing: asks for a keyframe until the first frame. When no stream frame came for more than 5 s and no
    /// input is queued or running, shows a CoreDevice screenshot (ReplayKit can pause while system UI is up): once,
    /// and again only after new input, since a still screen sends no frames and needs no new picture.
    private func watchStaleStream() {
        staleTask?.cancel()
        staleTask = Task { @MainActor [weak self] in
            var lastStillAt = Date.distantPast
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard let self, self.hasScreen else { return }
                if !self.hasScreenPicture { self.broadcastPeer?.requestKeyframe(channel: .screen) }
                let age = self.screenDecoder.latestFrame.map { Date().timeIntervalSince($0.receivedAt) } ?? .infinity
                guard age > 5, self.inputDepth == 0, !self.stillShotInFlight, self.fastTouchReady, !self.isLocked,
                      self.stillImage == nil || self.lastInputAt > lastStillAt, let services = self.services else { continue }
                self.stillShotInFlight = true
                lastStillAt = Date()
                let png = try? await services.screenshotPNG()
                self.stillShotInFlight = false
                // Still stale and still idle? Then show it.
                let stillStale = (self.screenDecoder.latestFrame.map { Date().timeIntervalSince($0.receivedAt) } ?? .infinity) > 5
                if stillStale, self.inputDepth == 0, let png, let image = NSImage(data: png) { self.stillImage = image }
            }
        }
    }

    func cameraJPEG(maxWidth: Int?) async throws -> Data {
        guard let frame = cameraDecoder.latestFrame, Date().timeIntervalSince(frame.receivedAt) < 5 else { throw HubError.noCameraFrame }
        return try await encode(frame, orientation: frame.orientation, maxWidth: maxWidth, format: .jpeg(quality: 0.8))
    }

    /// How to turn a screen frame upright: its mark, corrected like the window's picture (DeviceFrame.pictureOrientation).
    private func upright(_ frame: DecodedFrame) -> DeviceOrientation {
        DeviceFrame.pictureOrientation(tagged: frame.orientation, interface: interfaceOrientation, model: info?.model ?? "")
    }

    private func encode(_ frame: DecodedFrame, orientation: DeviceOrientation, maxWidth: Int?, format: FrameImageEncoder.Format) async throws -> Data {
        let encoder = imageEncoder
        let data = await Task.detached(priority: .userInitiated) {
            encoder.encode(frame.pixelBuffer, orientation: orientation, maxWidth: maxWidth, format: format)
        }.value
        guard let data else { throw HubError("Could not encode the image.") }
        return data
    }

    /// PNG of the current frame, synchronously (for drag and drop out of the mirror window).
    func currentFramePNG() -> Data? {
        guard let frame = screenDecoder.latestFrame else { return nil }
        return imageEncoder.encode(frame.pixelBuffer, orientation: upright(frame), maxWidth: nil, format: .png)
    }

    /// Saves the current frame to ~/Downloads/Mirror Howl and returns the file.
    @discardableResult
    /// Saves a screenshot in the Mac's screenshot folder and lists it with the received files.
    func saveScreenshot() async throws -> URL {
        let png = try await screenshotPNG(maxWidth: nil).png
        let folder = MacFolders.screenshots()
        let stamp = Self.stampFormatter.string(from: Date())
        let url = FileNames.uniqueURL(in: folder, name: "\(name) Screenshot \(stamp).png")
        try png.write(to: url)
        onScreenshotSaved?(url)
        return url
    }

    /// A screenshot was saved (MacModel lists it).
    @ObservationIgnored var onScreenshotSaved: ((URL) -> Void)?

    static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return f
    }()

    // MARK: Control

    /// Bundle id of the device app, to bring it forward. Falls back to this Mac app's prefix + ".MirrorHowl".
    var appBundleId: String? {
        if let id = info?.appBundleId, !id.isEmpty { return id }
        guard let mine = Bundle.main.bundleIdentifier, mine.hasSuffix(".MirrorHowlMac") else { return nil }
        return String(mine.dropLast(".MirrorHowlMac".count)) + ".MirrorHowl"
    }

    /// Control of the device: fast touch and its CoreDevice services. On iPhone and iPad it is returned even before
    /// fast touch is set up: input then fails with the Set Up Fast Touch step that is missing, and reading the screen
    /// (screenshots and text recognition) still works.
    func control() throws -> DeviceControl {
        if !family.isApple {
            guard android.controlOn else { throw HubError("Control is off on \(name). \(Self.androidControlOff)") }
            return deviceControl
        }
        return deviceControl
    }

    var deviceControl: DeviceControl {
        var control = baseDeviceControl
        let recording = recording
        control.onGesture = { g in recording.agentGesture(g) }
        return control
    }

    private var baseDeviceControl: DeviceControl {
        DeviceControl(touch: family.isApple ? hid : android, services: family.isApple ? services : nil, geometry: { [weak self] in
            await MainActor.run {
                guard let self else { return (CGSizeValue(width: 1, height: 1), .portrait) }
                let s = self.deviceSizePoints
                let o = self.interfaceOrientation ?? (s.width > s.height ? .landscapeRight : .portrait)
                return (CGSizeValue(width: s.width, height: s.height), o)
            }
        }, notReady: { [weak self] in
            guard let self else { return "The device is gone." }
            if await self.family.isApple { return await FastTouchSetupStore.shared.agentMessage(for: self) }
            return await "Control is off on \(self.name). \(Self.androidControlOff)"
        })
    }

    // MARK: Fast touch (CoreDevice HID)

    @ObservationIgnored private(set) var hid: CoreDeviceHID?
    @ObservationIgnored private(set) var services: CoreDeviceServices?
    var fastTouchStatus = "Not set up"
    var fastTouchReady = false
    var hardwareUDID: String?
    @ObservationIgnored private var fastTouchStarting = false

    // MARK: Live touch (the finger follows the mouse)

    /// True when mouse input can stream as live touches (fast touch ready). Otherwise the window classifies clicks,
    /// holds and drags after the mouse is released and sends them as whole gestures (they wait for fast touch).
    var liveTouchAvailable: Bool { family.isApple ? fastTouchReady && hid != nil : android.controlOn }
    @ObservationIgnored private var lastAndroidMove = Date.distantPast
    @ObservationIgnored private var liveTouchId = 0
    @ObservationIgnored private var liveDownAt: Date?

    /// Sends live touch events (device points) to fast touch at once, without waiting for anything.
    func liveTouch(_ events: [LiveTouchEvent]) {
        recording.liveTouch(events)
        if !family.isApple { androidLiveTouch(events); return }
        guard let hid, !events.isEmpty else { return }
        let s = deviceSizePoints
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

    /// Android: the mouse as one finger (0x60), moves at most every 16 ms (the doc's limit; up carries the last point).
    private func androidLiveTouch(_ events: [LiveTouchEvent]) {
        for e in events {
            switch e {
            case .down(let x, let y):
                liveTouchId += 1; liveDownAt = Date(); lastInputAt = Date()
                android.liveTouch(.down, x: x, y: y)
            case .move(let x, let y):
                guard Date().timeIntervalSince(lastAndroidMove) >= 0.016 else { continue }
                lastAndroidMove = Date()
                android.liveTouch(.move, x: x, y: y)
            case .up(let x, let y):
                android.liveTouch(.up, x: x, y: y)
                if let at = liveDownAt { traceInput("live touch \(liveTouchId) up after \(Int(Date().timeIntervalSince(at) * 1000)) ms via Android control") }
                liveDownAt = nil
                noteAction()
            case .cancel:
                android.liveTouch(.cancel, x: 0, y: 0)
            }
        }
    }

    /// Windows of this device that are key: while one is, the device is pinged every 5 s so a half-dead tunnel is found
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

    /// Finds the device's UDID with devicectl and starts its fast touch (once).
    // MARK: Android control (docs/android.md): the app's accessibility service, over the app connection

    /// Control for an Android phone (idle for iPhone and iPad).
    @ObservationIgnored let android = AndroidInjector()
    /// What to do on the phone while its control is off.
    static let androidControlOff = "Turn on control on the phone: open Mirror Howl and tap Turn On. If the switch is on but this stays, Android blocked it: in App Info, open the menu, Allow restricted settings, then switch Mirror Howl off and on."

    func controlStateChanged(_ state: AndroidControlState) {
        guard !family.isApple else { return }
        android.controlOn = state.accessibility
        fastTouchReady = state.accessibility
        fastTouchStatus = state.accessibility ? "Control on (accessibility service)" : Self.androidControlOff
        // Sharing that lost the Mac (it just restarted) reconnects by itself: the automatic start waits for it.
        deviceSaysSharing = state.screenSharing ? Date() : nil
        networkLog.info("\(self.name, privacy: .public): Android control \(state.accessibility ? "on" : "off", privacy: .public), sharing \(state.screenSharing ? "on" : "off", privacy: .public)")
    }

    func startFastTouch(force: Bool = false) {
        guard family.isApple else {
            if !fastTouchReady { fastTouchStatus = Self.androidControlOff }
            android.screenSize = CGSizeValue(width: deviceSizePoints.width, height: deviceSizePoints.height)
            return
        }
        guard force || (hid == nil && !fastTouchStarting), let model = info?.model else { return }
        fastTouchStarting = true
        hid?.stop()
        hid = nil
        services = nil
        fastTouchStatus = "Looking for \(name)"
        hidLog.info("\(self.name, privacy: .public): starting fast touch\(force ? " (retry)" : "", privacy: .public)")
        Task { [weak self] in
            guard let self else { return }
            defer { self.fastTouchStarting = false }
            // devicectl can come back empty for a moment (right after the Mac app starts, or while CoreDevice is busy):
            // look again a few times before saying the device can't be seen, or touch would stay off until it reconnects.
            var found: String?
            var outcome = CoreDeviceMatch.Outcome.missing
            for attempt in 0..<4 {
                if attempt > 0 {
                    hidLog.info("\(self.name, privacy: .public): devicectl does not list it yet, looking again (\(attempt))")
                    try? await Task.sleep(for: .seconds(2 << attempt))
                    guard self.isConnected, self.hid == nil else { return }
                }
                outcome = await DeviceDirectory.match(model: model, name: self.reportedName)
                if case .found(let u) = outcome { found = u; break }
                // Several devices of this model: looking again will not tell them apart.
                if case .ambiguous = outcome { break }
            }
            if case .ambiguous(let count) = outcome {
                hidLog.error("\(self.name, privacy: .public): \(count) devices of model \(model, privacy: .public) and none is named \(self.reportedName, privacy: .public); fast touch stays off")
                self.fastTouchStatus = "This Mac sees \(count) devices like \(self.name) and can't tell which one this is. Give each a different name in Settings, General, About, then reconnect."
                return
            }
            guard let udid = found else {
                hidLog.error("\(self.name, privacy: .public): devicectl does not list it; fast touch is off")
                self.fastTouchStatus = "This Mac can't see \(self.name) as a developer device. Turn on Developer Mode and connect it to this Mac once with a cable."
                return
            }
            self.hardwareUDID = udid
            hidLog.info("\(self.name, privacy: .public) (\(self.id, privacy: .public), model \(model, privacy: .public)): fast touch bound to \(udid, privacy: .public)")
            let fast = CoreDeviceHID(udid: udid, deviceName: self.reportedName)
            fast.onStatus = { [weak self] text, ready in
                Task { @MainActor in
                    guard let self else { return }
                    let wasReady = self.fastTouchReady
                    self.fastTouchStatus = text
                    self.fastTouchReady = ready
                    if ready, !wasReady { await self.refreshStatus(); self.maybeAutoStart(reason: "fast touch is ready") }
                }
            }
            self.hid = fast
            self.services = CoreDeviceServices(hid: fast)
            fast.start()
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // Never in front of input: skip while input runs, and poll less while the user is clicking.
                if self.inputDepth == 0 { await self.refreshStatus() }
                let busy = Date().timeIntervalSince(self.lastInputAt) < 30
                try? await Task.sleep(for: .seconds(busy ? 10 : 5))
            }
        }
    }

    /// The lock state and the interface orientation, from SpringBoard (about 50 and 100 ms).
    func refreshStatus() async {
        guard fastTouchReady, let services else { return }
        await refreshOrientation()
        guard let locked = try? await services.isLocked() else { return }
        let wasLocked = isLocked
        isLocked = locked
        guard locked != wasLocked else { return }
        networkLog.info("\(self.name, privacy: .public) is \(locked ? "locked" : "unlocked", privacy: .public)")
        if !locked { maybeAutoStart(reason: "the device was unlocked") }
    }

    /// Runs mirror-window actions one after another, in order.
    func perform(_ label: String, _ action: @escaping @Sendable (DeviceControl) async throws -> Void) {
        if !family.isApple {
            // Android: its accessibility service is the input path (no CoreDevice, no fast touch).
            guard android.controlOn else {
                traceInput("\(label) ignored: Android control is off")
                showToast(Self.androidControlOff)
                return
            }
        } else {
            guard hid != nil else {
                traceInput("\(label) ignored: fast touch is not set up")
                showToast("Fast touch isn't set up. See Settings, Control.")
                return
            }
            if !fastTouchReady { showToast("Connecting to \(name)") }
        }
        let control = deviceControl
        traceInput("dispatch \(label)")
        let previous = actionTask
        let queued = Date()
        inputDepth += 1
        lastInputAt = queued
        stillImage = nil // input wins over a stale picture
        actionTask = Task { [weak self] in
            await previous?.value
            defer { self?.inputDepth -= 1 }
            do {
                try await action(control)
                let ms = Int(Date().timeIntervalSince(queued) * 1000)
                traceInput("\(label) done in \(ms) ms via \(await control.inputPathName()) (click to reply)")
                self?.lastInputMilliseconds = ms
                self?.noteAction()
            } catch {
                traceInput("\(label) failed: \(error.localizedDescription)")
                self?.showToast(FriendlyError.text(for: error, device: self?.family.name ?? "device", context: label))
            }
        }
    }

    /// Mouse and keyboard input through the device's input backend, on the same ordered queue as other actions.
    func input(_ label: String, _ action: @escaping @Sendable (DeviceControl) async throws -> Void) {
        perform(label) { try await action($0) }
    }

    /// Home Screen, App Switcher, Control Center... (gestures computed from the current window size).
    func system(_ action: SystemAction) {
        let family = self.family
        perform(action.title) { control in
            let message = try await SystemGestures.perform(action, control: control, family: family, tuning: Self.gestureTuning())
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
            guard !self.family.isApple else { self.input("Typing") { try await $0.typeText(chunk) }; return }
            // Android types text, and Return presses the keyboard's action key: one inputText per line. It has no key
            // presses, so Delete and Tab are left out.
            if chunk.contains("\u{8}") { self.showToast("Delete isn't available on Android yet.") }
            let clean = chunk.filter { $0 != "\u{8}" && $0 != "\t" }
            let lines = clean.split(separator: "\n", omittingEmptySubsequences: false)
            for (i, line) in lines.enumerated() {
                let submit = i < lines.count - 1
                guard submit || !line.isEmpty else { continue }
                self.input("Typing") { try await $0.typeText(String(line) + (submit ? "\n" : "")) }
            }
        }
    }

    // MARK: Screen sharing

    private func maybeAutoStart(reason: String) {
        // The first connection of this session only, and the conditions to do it now (it waits for fast touch and an
        // unlocked device, which call here again).
        guard autoShare.mayAutoStart(settingOn: autoStartSharing), !hasScreen, !isStartingShare, !isLocked, fastTouchReady,
              isAppConnected else { return }
        updateAutoShare { $0.autoStarting() }
        Task {
            // The app says what it is doing right after it connects. A broadcast that is still running (the Mac app
            // just restarted) reconnects by itself within seconds: opening the sheet then would show Stop Sharing,
            // and a tap on it would end the broadcast.
            try? await Task.sleep(for: .milliseconds(600))
            if let since = deviceSaysSharing, Date().timeIntervalSince(since) < 30 {
                agentLog.info("\(self.name, privacy: .public): the device is still sharing, waiting for its broadcast to reconnect")
                for _ in 0..<150 where !hasScreen { try? await Task.sleep(for: .milliseconds(100)) }
            }
            guard !hasScreen, !isStartingShare, !autoShare.userStopped, isAppConnected else { return }
            agentLog.info("auto-starting screen sharing (once this session) because \(reason, privacy: .public)")
            _ = try? await startScreenShare(automatic: true)
        }
    }

    /// The user tapped Start Sharing in the device app, which is opening the system sheet: tap its Start Sharing from
    /// here when fast touch can, so one tap on the device is enough. Otherwise the user taps it as before.
    func confirmSheetOpenedByApp() {
        guard fastTouchReady, !hasScreen, !isStartingShare, !isLocked else { return }
        agentLog.info("\(self.name, privacy: .public): the app opened the sharing sheet, tapping Start Sharing")
        Task { _ = try? await startScreenShare(sheetOpenedByApp: true) }
    }

    /// The sharing sheet the device app last reported on screen, and when.
    @ObservationIgnored private var sheetFrame: (frame: SheetFrame, at: Date)?

    func sheetShown(_ frame: SheetFrame) {
        sheetFrame = (frame, Date())
        agentLog.info("\(self.name, privacy: .public): the sharing sheet is up")
    }

    /// Learned Start button spot for this model and orientation (UserDefaults, see SheetTap).
    private var sheetTapKey: String {
        "sheetTap." + SheetTap.key(model: info?.model ?? family.name, landscape: interfaceOrientation?.isLandscape ?? false)
    }

    /// Fast path: wait for the app to report the sheet (up to 2.5 s), then tap the learned spot at once. Returns the
    /// point tapped; the automation taps it again only while the sheet still shows Start.
    private func quickStartTap(since start: Date) async -> (x: Double, y: Double)? {
        // The report can arrive with the app's "opened the sheet" message, a moment before this start began.
        let since = start.addingTimeInterval(-1)
        for _ in 0..<250 {
            if let s = sheetFrame, s.at >= since { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard let sheet = sheetFrame, sheet.at >= since, appInFront,
              let data = UserDefaults.standard.data(forKey: sheetTapKey), let tap = try? JSONDecoder().decode(SheetTap.self, from: data),
              let control = try? control() else { return nil }
        let p = tap.point(in: sheet.frame)
        // The app reports the sheet when it appears. On iPhone 16 (iOS 27) it takes touches at once (a tap 7 to 14 ms
        // later took); on iPad Pro (iPadOS 27) it is still sliding in: a tap 300 ms later was ignored, 450 ms took.
        let delay = Self.sheetTapDelay(family: family)
        let wait = delay - Date().timeIntervalSince(sheet.at)
        if wait > 0 { try? await Task.sleep(for: .milliseconds(Int(wait * 1000))) }
        let waited = Int(Date().timeIntervalSince(sheet.at) * 1000)
        // A blind tap: only on the app's fresh word that the sheet is up now, with the app in front (a late tap, after
        // a reconnect or with another app in front, would land on whatever is on screen).
        guard QuickSheetGuard.mayTap(reportedAt: sheetFrame?.at, attemptStart: start, now: Date(), appInFront: isAppConnected && appInFront),
              sheetFrame?.at == sheet.at else {
            agentLog.info("\(self.name, privacy: .public): not tapping the learned Start spot (sheet report \(waited) ms old, app in front \(self.appInFront)); reading the screen instead")
            return nil
        }
        let tapStarted = Date()
        guard (try? await control.tap(x: p.x, y: p.y)) != nil else { return nil }
        let tapMs = Int(Date().timeIntervalSince(tapStarted) * 1000)
        if tapMs > 500 { agentLog.error("\(self.name, privacy: .public): the learned Start tap took \(tapMs) ms to go out") }
        agentLog.info("\(self.name, privacy: .public): sheet up after \(Int(sheet.at.timeIntervalSince(start) * 1000)) ms, tapped the learned Start spot \(waited) ms after it came up")
        return p
    }

    /// Seconds from the sheet's report to the tap: 0.5 on iPad, 0 on iPhone, unless set for tuning
    /// (`defaults write <bundle id> DMSheetTapDelayMs 100`).
    nonisolated static func sheetTapDelay(family: DeviceFamily) -> Double {
        if UserDefaults.standard.object(forKey: "DMSheetTapDelayMs") != nil {
            return Double(UserDefaults.standard.integer(forKey: "DMSheetTapDelayMs")) / 1000
        }
        return family == .ipad ? 0.5 : 0
    }

    private func learnSheetTap(x: Double, y: Double, since start: Date) {
        guard let sheet = sheetFrame, sheet.at >= start, let tap = SheetTap(tapX: x, tapY: y, sheet: sheet.frame),
              let data = try? JSONEncoder().encode(tap) else { return }
        UserDefaults.standard.set(data, forKey: sheetTapKey)
        agentLog.info("\(self.name, privacy: .public): learned the sheet's Start spot for \(self.sheetTapKey, privacy: .public)")
    }

    /// Starts sharing. `automatic`: the one automatic start of this session; otherwise someone asked (the Mac's Start
    /// Sharing, the device app's, or an agent), which also ends a remembered stop.
    func startScreenShare(sheetOpenedByApp: Bool = false, automatic: Bool = false) async throws -> String {
        if !automatic { updateAutoShare { $0.startRequested() } }
        if hasScreen { return "The screen is already shared." }
        if !family.isApple { return try await startAndroidShare() }
        guard !isStartingShare else { throw HubError("Screen sharing is already starting. Wait a few seconds, then take a screenshot.") }
        let control = try control()
        guard fastTouchReady else { throw HubError("Fast touch isn't ready for this \(family.name), so the Mac can't start sharing. Or tap Start Sharing in Mirror Howl on the \(family.name).") }
        isStartingShare = true
        shareMessage = "Starting sharing"
        defer { isStartingShare = false }
        // The device app already opened the sheet: the first "open" only waits for it; later ones (after an alert) open it.
        let pickerOpen = PickerOnce(skipFirst: sheetOpenedByApp)
        let startedAt = Date()
        var automation = ScreenShareAutomation(control: control, openPicker: { [weak self] in
            guard let self else { return }
            if pickerOpen.skip() { return }
            try await self.openBroadcastPicker()
        }, readScreen: { [weak self] in
            guard let self else { return [] }
            let shot = try await self.screenshotPNG(maxWidth: nil)
            return try await ScreenText.recognize(image: shot.png, screen: await control.screenSize())
        }, isStreaming: { [weak self] in
            await MainActor.run { self?.hasScreen ?? false }
        }, appInFront: { [weak self] in
            await MainActor.run { self.map { $0.isAppConnected && $0.appInFront } ?? false }
        })
        automation.quickStart = { [weak self] in await self?.quickStartTap(since: startedAt) }
        automation.knownUnlocked = sheetOpenedByApp
        automation.onStartedByTap = { [weak self] x, y in await self?.learnSheetTap(x: x, y: y, since: startedAt) }
        // Answer as soon as the picture arrives; the leftover panel is closed right after.
        automation.finishInBackground = true
        let flow = automation
        do {
            // Never leave "Starting" up: give the whole flow 45 s. Not a task group: it would wait for a step that hangs
            // (a CoreDevice request that never answers) and keep "Starting" up forever.
            let message = try await Deadline.run(seconds: 45, timeoutError: HubError("Starting sharing took too long. Take a screenshot to see the device, or tap Start Sharing on it.")) {
                try await flow.start()
            }
            shareMessage = nil
            agentLog.info("\(self.name, privacy: .public): \(message, privacy: .public) (\(Int(Date().timeIntervalSince(startedAt) * 1000)) ms)")
            return message
        } catch {
            agentLog.error("\(self.name, privacy: .public): starting sharing failed: \(error.localizedDescription, privacy: .public)")
            shareMessage = FriendlyError.text(for: error, device: family.name, context: "start sharing")
            throw error
        }
    }

    /// Android: the app opens Android's consent dialog and, with control on, its accessibility service taps Start.
    private func startAndroidShare() async throws -> String {
        guard let appPeer else { throw HubError.appNotConnected }
        guard !isStartingShare else { throw HubError("Screen sharing is already starting.") }
        isStartingShare = true
        defer { isStartingShare = false }
        let started = Date()
        appPeer.send(Frame(type: .openBroadcastPicker))
        for _ in 0..<200 where !hasScreen { try? await Task.sleep(for: .milliseconds(100)) }
        guard hasScreen else {
            throw HubError(android.controlOn ? "The phone did not start sharing. Take a look at the phone." : "Tap Start on the phone. \(Self.androidControlOff)")
        }
        agentLog.info("\(self.name, privacy: .public): Android sharing started (\(Int(Date().timeIntervalSince(started) * 1000)) ms)")
        return "Screen sharing started."
    }

    /// Brings the device app to the front and has it open its broadcast picker (the system's Start Sharing sheet).
    private func openBroadcastPicker() async throws {
        let peer = try await connectedAppPeer(bringToFront: true)
        // The picker only opens while the app is in front: wait for it to say so.
        for _ in 0..<30 where !appInFront { try? await Task.sleep(for: .milliseconds(100)) }
        peer.send(Frame(type: .openBroadcastPicker))
    }

    func stopScreenShare() async throws -> String {
        guard let peer = broadcastPeer else { return "The screen is not being shared." }
        updateAutoShare { $0.stoppedFromMac() }
        peer.send(.json(.stopBroadcast, Goodbye(reason: "Sharing was stopped from the Mac.")))
        for _ in 0..<30 where broadcastPeer != nil { try? await Task.sleep(for: .milliseconds(100)) }
        if broadcastPeer == nil { Task { await dismissStoppedAlert() } }
        return broadcastPeer == nil ? "Screen sharing stopped." : "Asked \(name) to stop sharing."
    }

    /// The broadcast extension ends a stop from the Mac without an error, so iOS shows no "Live Broadcast ... has
    /// stopped" alert. An older device app still raises it: close it (OK) so the device is left as it was and the next
    /// Start Sharing is not blocked by it. Only this alert, and only right after a stop from here.
    private func dismissStoppedAlert() async {
        guard fastTouchReady, let control = try? control() else { return }
        var taps = 0
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(600))
            guard let shot = try? await screenshotPNG(maxWidth: nil),
                  let items = try? await ScreenText.recognize(image: shot.png, screen: await control.screenSize()) else { continue }
            guard ScreenShareAutomation.isStoppedAlert(items) else { if taps > 0 { return }; continue }
            agentLog.info("\(self.name, privacy: .public): closing iOS's broadcast stopped alert after a stop from the Mac")
            // OK, again if the alert stays (an iPhone alert can ignore a tap), then Home, which always closes it.
            if taps < 2, let ok = ScreenShareAutomation.button(["OK"], in: items) {
                try? await control.tap(x: ok.centerX, y: ok.centerY)
            } else {
                try? await control.press(.home)
            }
            taps += 1
        }
    }

    // MARK: iPad app (camera, files)

    /// The app connection, opening the device app (or bringing it to the front) when it is not connected, or always
    /// with `bringToFront`.
    private func connectedAppPeer(bringToFront: Bool = false) async throws -> PeerConnection {
        if let appPeer, !bringToFront { return appPeer }
        guard let bundle = appBundleId, !isLocked else { throw isLocked ? HubError.locked : HubError.appNotConnected }
        guard fastTouchReady, let services else {
            if let appPeer { return appPeer }
            throw HubError.appNotConnected
        }
        try await services.launchApp(bundleId: bundle)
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
        let status = try await cameraReplies.wait(0, timeout: .seconds(8), timeoutError: HubError("The Mirror Howl app on \(name) did not answer. Make sure it is open and up to date."))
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
            return "Sent \(display) to \(self.name). " + family.savedFileLocation(ack.savedName ?? display)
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
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.control().setClipboardText(text)
                self.showToast("Sent the Mac clipboard to \(self.name)")
            } catch { self.showToast(FriendlyError.text(for: error, context: "set clipboard")) }
        }
    }

    func copyIPadClipboard() {
        Task { [weak self] in
            guard let self else { return }
            do {
                // Keep the Mac clipboard as it is when there is nothing to copy.
                guard let text = try await self.control().clipboardText(), !text.isEmpty else {
                    self.showToast("The \(self.family.name) clipboard has no text")
                    return
                }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                self.showToast("Copied the \(self.family.name) clipboard")
            } catch { self.showToast(FriendlyError.text(for: error, context: "get clipboard")) }
        }
    }
}

/// Folders the Mac app writes to.
enum MacFolders {
    /// ~/Downloads/Mirror Howl (the app has the Downloads entitlement).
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
        let url = URL(fileURLWithPath: home).appendingPathComponent("Downloads/Mirror Howl", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// Skips the first "open the picker" once (the device app opened the sheet itself), thread-safe.
final class PickerOnce: Sendable {
    private let pending: OSAllocatedUnfairLock<Bool>
    init(skipFirst: Bool) { pending = OSAllocatedUnfairLock(initialState: skipFirst) }
    func skip() -> Bool { pending.withLock { p in defer { p = false }; return p } }
}
