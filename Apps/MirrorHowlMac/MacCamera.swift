import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import Observation
import os
import SwiftUI
import SystemExtensions
import VideoToolbox
import MirrorHowlKit

let cameraLog = Logger(subsystem: "MirrorHowl", category: "camera")

/// Hands decoded camera frames from a device to whoever listens (the Mac camera writer). Thread safe.
final class FrameTap: @unchecked Sendable {
    private let lock = NSLock()
    private var _handler: (@Sendable (DecodedFrame) -> Void)?
    var handler: (@Sendable (DecodedFrame) -> Void)? {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }
}

/// Camera latency, from the time the device app got the frame (its clock, through the ping/pong clock sync) to three
/// points on the Mac: the whole frame arrived, decoded, and queued for Mirror Howl Camera. Every 5 s one line in
/// Console (MirrorHowl, camera) with p50 and p95 over the last 30 s, the frame rate and size. Numbers only.
final class CameraLatencyProbe: @unchecked Sendable {
    enum Stage: Int { case arrived, decoded, queued }

    private let lock = NSLock()
    private weak var peer: PeerConnection?
    private var samples: [[(at: UInt64, ms: Double)]] = [[], [], []]
    private var decodedInWindow = 0
    private var size = CGSize.zero
    private var lastLog = MonoClock.nowMicros()
    var deviceName = ""

    /// The connection the camera comes over (the app's), for its clock sync; nil when it goes away.
    func use(_ peer: PeerConnection?) { lock.withLock { self.peer = peer; samples = [[], [], []]; decodedInWindow = 0 } }

    func note(_ stage: Stage, capturedMicros: UInt64, size: CGSize? = nil) {
        let now = MonoClock.nowMicros()
        guard capturedMicros > 0, let peer = lock.withLock({ peer }),
              let ms = peer.clockSync.latencyMilliseconds(deviceCapture: capturedMicros, macShown: now), ms > -50, ms < 5000 else { return }
        let line: String? = lock.withLock {
            let now = MonoClock.nowMicros() // under the lock: never earlier than a time stored before
            samples[stage.rawValue].append((now, ms))
            samples[stage.rawValue].removeAll { $0.at + 30_000_000 < now }
            guard stage == .decoded else { return nil }
            decodedInWindow += 1
            if let size { self.size = size }
            let seconds = Double(now - lastLog) / 1_000_000
            guard seconds >= 5 else { return nil }
            defer { lastLog = now; decodedInWindow = 0 }
            func p(_ s: Stage, _ q: Double) -> Double {
                var stats = RollingStats(capacity: samples[s.rawValue].count)
                samples[s.rawValue].forEach { stats.add($0.ms) }
                return stats.percentile(q) ?? -1
            }
            return String(format: "%@: camera latency p50/p95 over 30 s: arrived %.0f/%.0f ms, decoded %.0f/%.0f ms, to Mac camera %.0f/%.0f ms (%d frames); now %.1f fps, %dx%d, %@, %@",
                          deviceName, p(.arrived, 50), p(.arrived, 95), p(.decoded, 50), p(.decoded, 95), p(.queued, 50), p(.queued, 95),
                          samples[Stage.decoded.rawValue].count, Double(decodedInWindow) / seconds, Int(self.size.width), Int(self.size.height),
                          peer.transport(.camera), peer.pathDescription)
        }
        if let line { cameraLog.info("\(line, privacy: .public)") }
    }
}

// MARK: Install

/// Installs and removes the camera extension (<bundle id>.systemextension inside this app) and reports its state.
final class CameraExtensionInstaller: NSObject, OSSystemExtensionRequestDelegate, @unchecked Sendable {
    enum Status: Equatable {
        case unknown, notInstalled, waitingForApproval, active, needsApplicationsFolder, failed(String)

        var text: String {
            switch self {
            case .unknown: return "Checking"
            case .notInstalled: return "Not installed"
            case .waitingForApproval: return "Waiting for approval in System Settings, General, Login Items & Extensions, Camera Extensions"
            case .active: return "Active"
            case .needsApplicationsFolder: return "Move Mirror Howl to the Applications folder to install the camera"
            case .failed(let m): return m
            }
        }
    }

    /// The camera extension inside this app (one source of truth: its own bundle, named after its identifier).
    static let bundledExtension: Bundle? = {
        let dir = Bundle.main.bundleURL.appending(path: "Contents/Library/SystemExtensions")
        let found = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return found.first { $0.pathExtension == "systemextension" }.flatMap(Bundle.init(url:))
    }()

    static var extensionID: String { bundledExtension?.bundleIdentifier ?? (Bundle.main.bundleIdentifier ?? "") + ".camera" }

    var onStatus: (@Sendable (Status) -> Void)?

    static var isInApplicationsFolder: Bool { Bundle.main.bundlePath.hasPrefix("/Applications/") }

    func check() {
        OSSystemExtensionManager.shared.submitRequest(.propertiesRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main).with(delegate: self))
    }

    func install() {
        guard Self.isInApplicationsFolder else { onStatus?(.needsApplicationsFolder); return }
        cameraLog.info("activating \(Self.extensionID, privacy: .public)")
        OSSystemExtensionManager.shared.submitRequest(.activationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main).with(delegate: self))
    }

    func uninstall() {
        cameraLog.info("deactivating \(Self.extensionID, privacy: .public)")
        OSSystemExtensionManager.shared.submitRequest(.deactivationRequest(forExtensionWithIdentifier: Self.extensionID, queue: .main).with(delegate: self))
    }

    // OSSystemExtensionRequestDelegate

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) { onStatus?(.waitingForApproval) }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        check() // activation and deactivation both end here; ask for the real state
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        cameraLog.error("system extension request failed: \(error.localizedDescription, privacy: .public)")
        onStatus?(.failed("The camera extension could not be changed. Try again, or check System Settings, Login Items & Extensions."))
    }

    private var triedUpdate = false

    /// The build of the extension inside this app.
    static var bundledVersion: String? { bundledExtension?.infoDictionary?["CFBundleVersion"] as? String }

    func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        if let enabled = properties.first(where: { $0.isEnabled }), let bundled = Self.bundledVersion,
           enabled.bundleVersion != bundled, Self.isInApplicationsFolder, !triedUpdate {
            triedUpdate = true // once per launch, never in a loop
            // This app carries a different build: replace the installed one (no approval needed for an update).
            cameraLog.info("updating the camera extension from build \(enabled.bundleVersion, privacy: .public) to \(bundled, privacy: .public)")
            install()
        } else if properties.contains(where: { $0.isEnabled }) { onStatus?(.active) }
        else if properties.contains(where: { $0.isAwaitingUserApproval }) { onStatus?(.waitingForApproval) }
        else { onStatus?(Self.isInApplicationsFolder ? .notInstalled : .needsApplicationsFolder) }
    }
}

private extension OSSystemExtensionRequest {
    func with(delegate: OSSystemExtensionRequestDelegate) -> Self { self.delegate = delegate; return self }
}

// MARK: Writing frames into the extension (CoreMediaIO sink stream)

/// Finds "Mirror Howl Camera", reads whether an app uses it, and writes frames into its sink stream.
final class CameraSinkWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var deviceID: CMIOObjectID?
    private var sinkStreamID: CMIOStreamID?
    private var queue: CMSimpleQueue?
    private var running = false
    private var transfer: VTPixelTransferSession?
    /// One pool per output size (720p, 1080p).
    private var pools: [Int: CVPixelBufferPool] = [:]
    private var formats: [Int: CMVideoFormatDescription] = [:]

    private func pool(for size: CGSize) -> CVPixelBufferPool? {
        let key = Int(size.width)
        if let p = pools[key] { return p }
        let attrs: [CFString: Any] = [
            kCVPixelBufferWidthKey: Int(size.width), kCVPixelBufferHeightKey: Int(size.height),
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
        ]
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &p)
        pools[key] = p
        return p
    }

    init() {
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        if let transfer { VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox) }
    }

    var isRunning: Bool { lock.withLock { running } }

    /// The camera device, found by name. Its id changes whenever the extension restarts (an update, a crash, a
    /// reinstall), so a remembered id is used only while it is still in the device list; otherwise the writer
    /// forgets its stream and starts again on the new device.
    private func findDevice() -> CMIOObjectID? {
        let devices = Self.objects(CMIOObjectID(kCMIOObjectSystemObject), selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices))
        if let id = lock.withLock({ deviceID }) {
            if devices.contains(id) { return id }
            cameraLog.info("Mirror Howl Camera restarted: finding it again")
            lock.withLock { deviceID = nil; sinkStreamID = nil; queue = nil; running = false }
        }
        for id in devices where Self.string(id, selector: CMIOObjectPropertySelector(kCMIOObjectPropertyName)) == VirtualCamera.deviceName {
            lock.withLock { deviceID = id }
            return id
        }
        return nil
    }

    var isDevicePresent: Bool { findDevice() != nil }

    /// True while any app reads the camera (the extension's custom "dmus" property).
    func isInUse() -> Bool {
        guard let device = findDevice() else { return false }
        return Self.string(device, selector: Self.fourCC(VirtualCamera.inUseSelector)) == "1"
    }

    func start() -> Bool {
        guard let device = findDevice() else { return false } // also drops a stream on a device that is gone
        if isRunning { return true }
        let streams = Self.objects(device, selector: CMIOObjectPropertySelector(kCMIODevicePropertyStreams))
        guard let sink = streams.first(where: { Self.string($0, selector: CMIOObjectPropertySelector(kCMIOObjectPropertyName)) == VirtualCamera.sinkStreamName })
                ?? streams.last else { return false }
        var unmanaged: Unmanaged<CMSimpleQueue>?
        let proc: CMIODeviceStreamQueueAlteredProc = { _, _, _ in }
        guard CMIOStreamCopyBufferQueue(sink, proc, nil, &unmanaged) == noErr, let q = unmanaged?.takeRetainedValue() else {
            cameraLog.error("could not get the camera's input queue")
            return false
        }
        guard CMIODeviceStartStream(device, sink) == noErr else { cameraLog.error("could not start the camera's input"); return false }
        lock.withLock { sinkStreamID = sink; queue = q; running = true }
        cameraLog.info("writing into Mirror Howl Camera")
        return true
    }

    func stop() {
        let ids = lock.withLock { () -> (CMIOObjectID, CMIOStreamID)? in
            defer { running = false; queue = nil }
            guard running, let d = deviceID, let s = sinkStreamID else { return nil }
            return (d, s)
        }
        if let (d, s) = ids { CMIODeviceStopStream(d, s) }
    }

    /// Converts a decoded frame to BGRA at 1920 x 1080 when the camera sends at least that, else 1280 x 720
    /// (letterboxed, never mirrored), and queues it. The extension fits it to the format the app chose.
    /// True when the frame was queued.
    @discardableResult
    func write(_ frame: DecodedFrame) -> Bool {
        let input = CGSize(width: CVPixelBufferGetWidth(frame.pixelBuffer), height: CVPixelBufferGetHeight(frame.pixelBuffer))
        let size = VirtualCamera.outputSize(input: input, allow1080: true)
        guard let (q, transfer, pool) = lock.withLock({ () -> (CMSimpleQueue, VTPixelTransferSession, CVPixelBufferPool)? in
            guard running, let queue, let transfer, let pool = pool(for: size) else { return nil }
            return (queue, transfer, pool)
        }) else { return false }
        guard CMSimpleQueueGetCount(q) < CMSimpleQueueGetCapacity(q) else { return false } // the extension is behind: drop
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out, VTPixelTransferSessionTransferImage(transfer, from: frame.pixelBuffer, to: out) == noErr else { return false }
        let key = Int(size.width)
        let format: CMVideoFormatDescription? = lock.withLock {
            if let f = formats[key] { return f }
            var f: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: out, formatDescriptionOut: &f)
            formats[key] = f
            return f
        }
        guard let format else { return false }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: VirtualCamera.frameRate),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(allocator: nil, imageBuffer: out, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                                                 formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample else { return false }
        // The queue takes ownership; the extension releases it after reading.
        return CMSimpleQueueEnqueue(q, element: Unmanaged.passRetained(sample).toOpaque()) == noErr
    }

    // MARK: CoreMediaIO helpers

    static func fourCC(_ s: String) -> CMIOObjectPropertySelector {
        s.utf8.prefix(4).reduce(0) { ($0 << 8) | CMIOObjectPropertySelector($1) }
    }

    private static func address(_ selector: CMIOObjectPropertySelector) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: selector, mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    static func objects(_ object: CMIOObjectID, selector: CMIOObjectPropertySelector) -> [CMIOObjectID] {
        var addr = address(selector)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(object, &addr, 0, nil, size, &used, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(used) / MemoryLayout<CMIOObjectID>.size))
    }

    static func string(_ object: CMIOObjectID, selector: CMIOObjectPropertySelector) -> String? {
        var addr = address(selector)
        guard CMIOObjectHasProperty(object, &addr) else { return nil }
        var value: Unmanaged<CFString>?
        var used: UInt32 = 0
        let size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard CMIOObjectGetPropertyData(object, &addr, 0, nil, size, &used, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

// MARK: Manager

/// "Use iPhone or iPad as Mac camera": installs the extension, feeds it the active device's camera, and turns that
/// camera on while an app uses "Mirror Howl Camera" (front camera by default) and off 10 s after the last one stops.
@MainActor
@Observable
final class MacCamera {
    var status: CameraExtensionInstaller.Status = .unknown
    var enabled: Bool = UserDefaults.standard.object(forKey: "useAsMacCamera") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "useAsMacCamera"); if !enabled { stopFeeding() } }
    }
    private(set) var inUse = false
    private(set) var feedingDeviceName: String?
    /// The device that feeds the webcam, chosen in Settings; nil follows the active window.
    var sourceDeviceId: String? = UserDefaults.standard.string(forKey: "webcamSource") {
        didSet { UserDefaults.standard.set(sourceDeviceId, forKey: "webcamSource") }
    }

    @ObservationIgnored private let installer = CameraExtensionInstaller()
    @ObservationIgnored private let writer = CameraSinkWriter()
    @ObservationIgnored private var poll: Task<Void, Never>?
    @ObservationIgnored private var startedByMac = false
    @ObservationIgnored private var idleSince: Date?
    @ObservationIgnored private weak var feeding: DeviceController?

    init() {
        installer.onStatus = { [weak self] status in Task { @MainActor in self?.statusChanged(status) } }
    }

    func start(model: MacModel) {
        installer.check()
        poll?.cancel()
        poll = Task { [weak self, weak model] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let model else { return }
                await self.tick(model)
            }
        }
    }

    func install() { status = .unknown; installer.install() }
    func uninstall() { stopFeeding(); installer.uninstall() }

    private func statusChanged(_ s: CameraExtensionInstaller.Status) {
        status = s
        cameraLog.info("camera extension: \(s.text, privacy: .public)")
    }

    /// The device that feeds the Mac camera: the one chosen in Settings if its app is connected. Otherwise
    /// (Automatic) the device already feeding it keeps doing so while connected, so focusing another device's
    /// window never moves the webcam; only when there is none, the active window's device, else the first one.
    private func source(_ model: MacModel) -> DeviceController? {
        if let id = sourceDeviceId, let d = model.device(id), d.isAppConnected { return d }
        if let d = feeding, d.isAppConnected { return d }
        if let d = model.selectedDevice, d.isAppConnected { return d }
        return model.connectedDevices.first { $0.isAppConnected }
    }

    private func tick(_ model: MacModel) async {
        guard enabled, status == .active else { if feeding != nil { stopFeeding() }; return }
        let used = writer.isInUse()
        if used != inUse { inUse = used; cameraLog.info("Mac camera \(used ? "in use" : "idle", privacy: .public)") }
        guard let device = source(model) else { return }
        if feeding !== device {
            // Switching devices: turn off the camera the Mac turned on for the previous one.
            if let previous = feeding, startedByMac {
                startedByMac = false
                Task { _ = try? await previous.setCamera(on: false, position: nil) }
            }
            attach(device)
        }

        if used { idleSince = nil; _ = writer.start() } else if idleSince == nil { idleSince = Date() }
        let idle = idleSince.map { Date().timeIntervalSince($0) } ?? 0
        switch VirtualCamera.demand(inUse: used, cameraOn: device.cameraOn, startedByMac: startedByMac, idleFor: idle) {
        case .start:
            startedByMac = true
            _ = try? await device.setCamera(on: true, position: .front)
        case .stop:
            startedByMac = false
            _ = try? await device.setCamera(on: false, position: nil)
            writer.stop()
        case .keep:
            if !used, !device.cameraOn { writer.stop() }
        }
    }

    private func attach(_ device: DeviceController) {
        feeding?.cameraTap.handler = nil
        feeding = device
        feedingDeviceName = device.name
        cameraLog.info("webcam picture from \(device.name, privacy: .public)")
        let writer = self.writer
        let probe = device.cameraLatency
        device.cameraTap.handler = { frame in
            if writer.write(frame) { probe.note(.queued, capturedMicros: frame.capturedMicros) }
        }
    }

    private func stopFeeding() {
        feeding?.cameraTap.handler = nil
        feeding = nil
        feedingDeviceName = nil
        writer.stop()
    }
}

/// Settings: which iPhone or iPad feeds Mirror Howl Camera.
struct WebcamSourcePicker: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        let cam = model.macCamera
        // A saved device that is no longer in the list (forgotten, or paired again under a new id) matched no tag,
        // so the picker showed nothing. The camera already falls back to Automatic then, so show Automatic.
        let known = cam.sourceDeviceId.flatMap { id in model.devices.contains { $0.id == id } ? id : nil }
        let selection = Binding<String?>(get: { known }, set: { cam.sourceDeviceId = $0 })
        Picker("Picture from", selection: selection) {
            Text(known == nil ? cam.feedingDeviceName.map { "Automatic (\($0))" } ?? "Automatic" : "Automatic").tag(String?.none)
            ForEach(model.devices, id: \.id) { d in
                Text(d.name).tag(String?.some(d.id))
            }
        }
    }
}
