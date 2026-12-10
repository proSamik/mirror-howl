import CoreMedia
import Foundation
import ReplayKit
import MirrorKit

/// Broadcast Upload Extension: receives the whole iPad screen from ReplayKit, encodes it to H.264 and sends it
/// to the paired Mac on the screen channel. Runs in its own process with a ~50 MB memory limit, so nothing is
/// buffered: frames the network cannot take right away are dropped and the next keyframe resyncs the Mac.
final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {
    private let settings = SharedSettings()
    private let clientLock = NSLock()
    private var _client: MirrorClient?
    /// Read from ReplayKit's and the encoder's threads, cleared when the broadcast ends.
    private var client: MirrorClient? {
        get { clientLock.withLock { _client } }
        set { clientLock.withLock { _client = newValue } }
    }
    /// Native resolution, HEVC (H.264 if HEVC cannot start), up to 60 fps, adaptive bit rate.
    private let encoder = H264Encoder(settings: .screen)
    private var peakMemory: UInt64 = 0
    private var lastMemoryLog = Date.distantPast
    private let stateLock = NSLock()
    private var lastOrientation: DeviceOrientation?
    private var lastPixelSize: CGSize?
    private var configSent = false
    private var finished = false
    /// The app's Stop Sharing button.
    private var stopObserver: BroadcastSignal.Observer?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        guard let token = settings.token, settings.isPaired else {
            finish("Pair with your Mac first: open Device Mirroring and enter the code shown on the Mac.")
            return
        }
        setBroadcasting(true)
        stopObserver = BroadcastSignal.observe(BroadcastSignal.stop) { [weak self] in
            guard let self else { return }
            self.finish("Sharing stopped on the \(self.settings.family.name).")
        }
        let hello = Hello(deviceId: settings.deviceId, deviceName: settings.deviceName, token: token, role: .broadcast)
        let client = MirrorClient(opening: .hello(hello))
        client.onStateChange = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.stateLock.withLock { self.lastOrientation = nil; self.configSent = false }
                self.encoder.resendConfig()
            case .failed(let kind):
                self.finish(FriendlyError.message(kind).text)
            case .closed:
                self.finish(FriendlyError.message(.macNotFound).text)
            default:
                break
            }
        }
        // The Mac can ask to stop sharing (Stop Sharing button or the stop_screen_share tool).
        client.onFrame = { [weak self] frame in
            if frame.type == .requestKeyframe { self?.encoder.resendConfig(); return }
            if frame.type == .videoFeedback, let fb = try? frame.decodeJSON(VideoFeedback.self), fb.channel == Channel.screen.rawValue {
                self?.encoder.reportLoss(percent: fb.lossPercent); return
            }
            guard frame.type == .stopBroadcast else { return }
            self?.finish(FriendlyError.message(.stoppedFromMac).text)
        }
        encoder.onConfig = { [weak self] config in
            guard let self, let client = self.client else { return }
            client.sendConfig(config.frame(channel: .screen))
            self.stateLock.withLock { self.configSent = true }
        }
        encoder.onFrame = { [weak self] frame in
            guard let self, let client = self.client else { return }
            guard self.stateLock.withLock({ self.configSent }) else { self.encoder.requestKeyframe(); return }
            if !client.sendVideo(frame.frame(channel: .screen), isKeyframe: frame.isKeyframe) {
                self.encoder.reportDrop() // keyframe next, and a lower bit rate
            }
        }
        self.client = client
        client.connect(to: settings.macEndpoints())
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video, let client, client.isReady,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let raw = (CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber)?.uint32Value ?? 1
        let orientation = DeviceOrientation(cgOrientationRawValue: raw)
        let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))

        let sendInfo = stateLock.withLock { () -> Bool in
            if orientation != lastOrientation || size != lastPixelSize {
                lastOrientation = orientation
                lastPixelSize = size
                return true
            }
            return false
        }
        if sendInfo {
            client.send(.json(.deviceInfo, settings.deviceInfo(pixelSize: size, orientation: orientation)))
        }
        encoder.encode(pixelBuffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer), orientation: orientation)
        reportMemory()
    }

    /// The extension may use about 50 MB. Every 5 s: logs it (Console, DeviceMirroring, network) and tells the Mac, so
    /// a kill near the limit can be told apart from a network problem.
    private func reportMemory() {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return }
        let (now, peak, due) = stateLock.withLock { () -> (UInt64, UInt64, Bool) in
            peakMemory = max(peakMemory, info.phys_footprint)
            let due = Date().timeIntervalSince(lastMemoryLog) > 5
            if due { lastMemoryLog = Date() }
            return (info.phys_footprint, peakMemory, due)
        }
        guard due else { return }
        networkLog.info("broadcast memory now \(now / 1_048_576) MB, peak \(peak / 1_048_576) MB")
        client?.send(.json(.extensionStatus, ExtensionStatus(memoryMB: Int(now / 1_048_576), peakMB: Int(peak / 1_048_576))))
    }

    /// ReplayKit pauses when the device locks: tell the Mac (it shows "iPhone Is Locked" instead of a frozen picture).
    override func broadcastPaused() {
        networkLog.info("broadcast paused (device locked?)")
        client?.send(.json(.extensionStatus, ExtensionStatus(paused: true)))
    }

    override func broadcastResumed() {
        networkLog.info("broadcast resumed")
        client?.send(.json(.extensionStatus, ExtensionStatus(paused: false)))
        encoder.resendConfig()
    }

    override func broadcastFinished() {
        stateLock.withLock { finished = true }
        setBroadcasting(false)
        client?.onStateChange = nil
        client?.close(reason: "Sharing stopped on the \(settings.family.name).")
        client = nil
        encoder.invalidate()
    }

    private func finish(_ message: String) {
        let already = stateLock.withLock { () -> Bool in defer { finished = true }; return finished }
        guard !already else { return }
        setBroadcasting(false)
        let error = NSError(domain: "DeviceMirroring", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        DispatchQueue.main.async { self.finishBroadcastWithError(error) }
    }

    /// Tells the app (its Start/Stop Sharing button) whether the screen is shared.
    private func setBroadcasting(_ on: Bool) {
        settings.isBroadcasting = on
        BroadcastSignal.post(BroadcastSignal.changed)
    }
}
