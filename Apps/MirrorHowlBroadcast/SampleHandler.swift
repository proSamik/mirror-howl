import CoreMedia
import Foundation
import ReplayKit
import MirrorHowlKit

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
    /// Since when the connection to the Mac is lost (nil while connected). The Mac app may be restarting: the
    /// broadcast keeps trying to connect for `reconnectWindow` before it ends.
    private var lostSince: Date?
    private let reconnectWindow: TimeInterval = 30
    /// The broadcast reached the Mac once. Before that, a Mac that doesn't answer (its app closed, asleep, another
    /// network) ends the broadcast after `ReconnectNotice.quietPeriod`, not the full `reconnectWindow`.
    private var everConnected = false
    /// The Mac asked for the device's sound (it is recording with sound), on the current connection. Under `stateLock`.
    private var soundOn = false
    private var loggedSoundFormat = false
    /// Sound runs ReplayKit handed over, and runs sent to the Mac (reported with the memory, for the Mac's log).
    private var soundIn = 0
    /// The oldest run ReplayKit handed over since the last report, ms.
    private var soundAgeMax = 0.0
    private var soundOut = 0

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        guard let token = settings.token, settings.isPaired else {
            finish("Pair with your Mac first: open Mirror Howl and enter the code shown on the Mac.")
            return
        }
        setBroadcasting(true)
        stopObserver = BroadcastSignal.observe(BroadcastSignal.stop) { [weak self] in
            guard let self else { return }
            self.finish("Sharing stopped on the \(self.settings.family.name).", quietly: true)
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
        connect(token: token)
    }

    /// A new connection to the Mac (at the start, and again after it was lost).
    private func connect(token: String) {
        let hello = Hello(deviceId: settings.deviceId, deviceName: settings.deviceName, token: token, role: .broadcast,
                          features: [MirrorProtocol.featureDeviceAudio, MirrorProtocol.featureItemWaiting])
        let client = MirrorClient(opening: .hello(hello))
        client.onStateChange = { [weak self, weak client] state in
            guard let self, let client, self.client === client else { return }
            switch state {
            case .ready:
                self.stateLock.withLock {
                    self.lastOrientation = nil; self.lastPixelSize = nil; self.configSent = false; self.lostSince = nil
                    self.everConnected = true
                    self.soundOn = false // a new connection: the Mac asks again if it wants sound
                }
                self.encoder.resendConfig()
            case .failed(let kind) where Self.endsAtOnce(kind, everConnected: self.stateLock.withLock { self.everConnected }):
                self.finish(self.reason(kind))
            case .failed(let kind):
                self.lost(token: token, message: self.reason(kind))
            case .closed:
                self.lost(token: token, message: self.reason(.macNotFound))
            default:
                break
            }
        }
        // The Mac can ask to stop sharing (Stop Sharing button or the stop_screen_share tool).
        client.onFrame = { [weak self] frame in
            if frame.type == .requestKeyframe { self?.encoder.resendConfig(); return }
            if frame.type == .audioCommand, let cmd = try? frame.decodeJSON(AudioCommand.self) { self?.setSound(cmd.on); return }
            // The Mac holds a file, link or text for the app, which is closed: say so, so the person opens it.
            if frame.type == .itemWaiting, let notice = try? frame.decodeJSON(ItemWaiting.self) {
                networkLog.info("the Mac holds a \(notice.kind.rawValue, privacy: .public) for the app: notifying")
                Task { await ItemNotifications.waiting(notice) }
                return
            }
            if frame.type == .videoFeedback, let fb = try? frame.decodeJSON(VideoFeedback.self), fb.channel == Channel.screen.rawValue {
                self?.encoder.reportLoss(percent: fb.lossPercent); return
            }
            guard frame.type == .stopBroadcast else { return }
            self?.finish(FriendlyError.message(.stoppedFromMac).text, quietly: true)
        }
        self.client = client
        client.connect(to: settings.macEndpoints())
    }

    /// The text iOS shows when the broadcast ends ("Can't reach Samik's MacBook Air. Open Mirror Howl on the Mac, ...").
    private func reason(_ kind: FriendlyError.Kind) -> String {
        FriendlyError.message(kind, mac: settings.macName).text
    }

    /// A failure that retrying cannot fix: the Mac refused this device or asked to stop; before the first connection,
    /// anything the person must fix (Local Network off, and only when iOS said so).
    static func endsAtOnce(_ kind: FriendlyError.Kind, everConnected: Bool) -> Bool {
        switch kind {
        case .notPaired, .versionMismatch, .stoppedFromMac: return true
        default: return !everConnected && FriendlyError.message(kind).needsUser
        }
    }

    /// The connection to the Mac is gone (the Mac app quit or restarted, or the network dropped): try again every 2 s
    /// for `reconnectWindow`, then end the broadcast with `message`.
    private func lost(token: String, message: String) {
        let (since, done) = stateLock.withLock { () -> (Date, Bool) in
            if lostSince == nil { lostSince = Date() }
            return (lostSince!, finished)
        }
        guard !done else { return }
        let window = stateLock.withLock { everConnected } ? reconnectWindow : ReconnectNotice.quietPeriod
        guard Date().timeIntervalSince(since) < window else { finish(message); return }
        networkLog.info("broadcast lost the Mac; trying again")
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !self.stateLock.withLock({ self.finished }) else { return }
            self.connect(token: token)
        }
    }

    /// The Mac asked for the device's sound (to play it live while sharing, or for a recording) or stopped asking.
    /// ReplayKit always hands the extension the apps' sound; it is only sent while asked for.
    private func setSound(_ on: Bool) {
        stateLock.withLock { soundOn = on }
        networkLog.info("device sound \(on ? "on" : "off", privacy: .public)")
        client?.send(.json(.audioStatus, AudioStatus(on: on), channel: .screen))
    }

    /// App sound from ReplayKit (`audioApp`, usually 44.1 or 48 kHz, 16-bit, sometimes big-endian) as s16le to the Mac.
    private func sendSound(_ sampleBuffer: CMSampleBuffer, client: MirrorClient) {
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM else { return }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0 else { return }
        var blockBuffer: CMBlockBuffer?
        var sizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sampleBuffer, bufferListSizeNeededOut: &sizeNeeded, bufferListOut: nil,
                                                                bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                flags: 0, blockBufferOut: nil)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        let list = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: list,
                                                                      bufferListSize: sizeNeeded, blockBufferAllocator: nil,
                                                                      blockBufferMemoryAllocator: nil,
                                                                      flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                                                                      blockBufferOut: &blockBuffer) == noErr else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(list).compactMap { b -> Data? in
            b.mData.map { Data(bytes: $0, count: Int(b.mDataByteSize)) }
        }
        let layout = PCMConvert.Layout(channels: Int(asbd.mChannelsPerFrame), bitsPerChannel: Int(asbd.mBitsPerChannel), formatFlags: asbd.mFormatFlags)
        if !stateLock.withLock({ defer { loggedSoundFormat = true }; return loggedSoundFormat }) {
            networkLog.info("device sound: \(Int(asbd.mSampleRate)) Hz, \(asbd.mChannelsPerFrame) ch, \(asbd.mBitsPerChannel) bit, flags \(asbd.mFormatFlags)")
        }
        guard let pcm = PCMConvert.s16le(buffers, layout: layout) else { return }
        // The sample's time is on the host clock; send it on the monotonic clock the video uses.
        let age = CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), CMSampleBufferGetPresentationTimeStamp(sampleBuffer)))
        let now = MonoClock.nowMicros()
        if age.isFinite { stateLock.withLock { soundAgeMax = max(soundAgeMax, age * 1000) } }
        let pts = age.isFinite && age > 0 && age < 5 ? now - UInt64(age * 1_000_000) : now
        if client.sendAudio(AudioFrame(ptsMicroseconds: pts, sampleRate: Int(asbd.mSampleRate), channels: min(2, layout.channels), samples: pcm).frame()) {
            stateLock.withLock { soundOut += 1 }
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        if sampleBufferType == .audioApp {
            let on = stateLock.withLock { soundIn += 1; return soundOn }
            if let client, client.isReady, on { sendSound(sampleBuffer, client: client) }
            return
        }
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

    /// The extension may use about 50 MB. Every 5 s: logs it (Console, MirrorHowl, network) and tells the Mac, so
    /// a kill near the limit can be told apart from a network problem.
    private func reportMemory() {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return }
        let (now, peak, due, soundIn, soundOut, soundAge) = stateLock.withLock { () -> (UInt64, UInt64, Bool, Int, Int, Int) in
            peakMemory = max(peakMemory, info.phys_footprint)
            let due = Date().timeIntervalSince(lastMemoryLog) > 5
            if due { lastMemoryLog = Date() }
            let age = Int(soundAgeMax)
            if due { soundAgeMax = 0 }
            return (info.phys_footprint, peakMemory, due, self.soundIn, self.soundOut, age)
        }
        guard due else { return }
        networkLog.info("broadcast memory now \(now / 1_048_576) MB, peak \(peak / 1_048_576) MB, sound runs in \(soundIn) out \(soundOut), oldest \(soundAge) ms")
        client?.send(.json(.extensionStatus, ExtensionStatus(memoryMB: Int(now / 1_048_576), peakMB: Int(peak / 1_048_576),
                                                             soundIn: soundIn, soundOut: soundOut, soundAgeMs: soundAge)))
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

    /// Ends the broadcast. iOS shows "Live Broadcast to Mirror Howl has stopped due to: <message>" for an error.
    /// `quietly` (a stop someone asked for, on the Mac or in the app): ends it with no error, which iOS takes as a
    /// normal end and shows no alert. Swift only takes a non-nil error, so the method is called through its
    /// Objective-C entry point.
    private func finish(_ message: String, quietly: Bool = false) {
        let already = stateLock.withLock { () -> Bool in defer { finished = true }; return finished }
        guard !already else { return }
        setBroadcasting(false)
        networkLog.info("ending the broadcast\(quietly ? " quietly" : "", privacy: .public): \(message, privacy: .public)")
        DispatchQueue.main.async {
            if quietly {
                self.finishWithoutError()
            } else {
                self.finishBroadcastWithError(NSError(domain: "MirrorHowl", code: 1, userInfo: [NSLocalizedDescriptionKey: message]))
            }
        }
    }

    private func finishWithoutError() {
        typealias Finish = @convention(c) (AnyObject, Selector, NSError?) -> Void
        let selector = #selector(RPBroadcastSampleHandler.finishBroadcastWithError(_:))
        unsafeBitCast(method(for: selector), to: Finish.self)(self, selector, nil)
    }

    /// Tells the app (its Start/Stop Sharing button) whether the screen is shared.
    private func setBroadcasting(_ on: Bool) {
        settings.isBroadcasting = on
        BroadcastSignal.post(BroadcastSignal.changed)
    }
}
