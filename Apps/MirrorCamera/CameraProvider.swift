import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import IOKit.audio
import os
import VideoToolbox
import MirrorKit

let cameraLog = Logger(subsystem: "DeviceMirroring.Camera", category: "extension")

/// "Device Mirroring Camera": a virtual webcam for every Mac app.
///
/// Two streams, as in Apple's WWDC22 "Create camera extensions with Core Media IO":
/// - a source stream that apps (FaceTime, Zoom, OBS, browsers) read;
/// - a sink stream that the Device Mirroring Mac app writes the iPhone or iPad camera frames into.
/// Frames are sent at 30 fps. When no fresh frame came in (0.5 s), a dark placeholder is sent instead, never a frozen
/// or garbage picture. While any app reads the camera, the device property "dmus" is "1", so the Mac app can turn the
/// device camera on (and off again 10 s after the last app stops).
final class CameraDeviceSource: NSObject, CMIOExtensionDeviceSource, @unchecked Sendable {
    private(set) var device: CMIOExtensionDevice!
    private var sourceStream: CameraStreamSource!
    private var sinkStream: CameraStreamSink!

    private let queue = DispatchQueue(label: "devicemirroring.camera.frames", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var sinkTimer: DispatchSourceTimer?
    private let lock = NSLock()
    private var latest: (buffer: CVPixelBuffer, at: Date)?
    /// Offered formats: 1280 x 720 and 1920 x 1080, 30 fps. Apps pick one (activeFormatIndex).
    let sizes = [VirtualCamera.standardSize, VirtualCamera.fullHDSize]
    private var placeholders: [CVPixelBuffer?] = []
    private var formatDescriptions: [CMVideoFormatDescription] = []
    private var pools: [CVPixelBufferPool?] = []
    private var activeIndex = 0
    private var formatDescription: CMVideoFormatDescription { lock.withLock { formatDescriptions[activeIndex] } }
    private var size: CGSize { lock.withLock { sizes[activeIndex] } }
    private var sourceClients = 0
    private var sinkClient: CMIOExtensionClient?
    private var transfer: VTPixelTransferSession?
    private var loggedSendFailure = false

    init(localizedName: String) {
        super.init()
        device = CMIOExtensionDevice(localizedName: localizedName, deviceID: VirtualCamera.deviceID, legacyDeviceID: nil, source: self)

        let frameDuration = CMTime(value: 1, timescale: VirtualCamera.frameRate)
        var streamFormats: [CMIOExtensionStreamFormat] = []
        for size in sizes {
            let w = Int32(size.width), h = Int32(size.height)
            var desc: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA, width: w, height: h,
                                           extensions: nil, formatDescriptionOut: &desc)
            formatDescriptions.append(desc!)
            let attrs: [CFString: Any] = [
                kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
            pools.append(pool)
            placeholders.append(PlaceholderFrame.render(width: Int(w), height: Int(h)))
            streamFormats.append(CMIOExtensionStreamFormat(formatDescription: desc!, maxFrameDuration: frameDuration,
                                                           minFrameDuration: frameDuration, validFrameDurations: nil))
        }
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        if let transfer { VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox) }

        sourceStream = CameraStreamSource(localizedName: VirtualCamera.sourceStreamName, streamID: VirtualCamera.sourceStreamID,
                                          formats: streamFormats, owner: self)
        sinkStream = CameraStreamSink(localizedName: VirtualCamera.sinkStreamName, streamID: VirtualCamera.sinkStreamID,
                                      formats: streamFormats, owner: self)
        do {
            try device.addStream(sourceStream.stream)
            try device.addStream(sinkStream.stream)
        } catch {
            cameraLog.error("could not add streams: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Device properties

    static let inUse = CMIOExtensionProperty(rawValue: VirtualCamera.inUseProperty)

    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel, Self.inUse] }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let p = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { p.transportType = kIOAudioDeviceTransportTypeVirtual }
        if properties.contains(.deviceModel) { p.model = "Device Mirroring" }
        if properties.contains(Self.inUse) {
            let used = lock.withLock { sourceClients > 0 }
            p.setPropertyState(CMIOExtensionPropertyState<AnyObject>(value: (used ? "1" : "0") as NSString), forProperty: Self.inUse)
        }
        return p
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    private func notifyInUse() {
        let used = lock.withLock { sourceClients > 0 }
        let state = CMIOExtensionPropertyState<AnyObject>(value: (used ? "1" : "0") as NSString)
        device.notifyPropertiesChanged([Self.inUse: state])
    }

    // MARK: Source (apps read)

    func startSource() {
        let first = lock.withLock { () -> Bool in sourceClients += 1; return sourceClients == 1 }
        notifyInUse()
        guard first else { return }
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(VirtualCamera.frameRate), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.sendFrame() }
        t.resume()
        timer = t
    }

    func stopSource() {
        let last = lock.withLock { () -> Bool in sourceClients = max(0, sourceClients - 1); return sourceClients == 0 }
        notifyInUse()
        guard last else { return }
        timer?.cancel()
        timer = nil
    }

    private func sendFrame() {
        let now = Date()
        let fresh = lock.withLock { () -> CVPixelBuffer? in
            guard let latest, now.timeIntervalSince(latest.at) < VirtualCamera.staleAfter else { return nil }
            return latest.buffer
        }
        let index = lock.withLock { activeIndex }
        guard let image = fresh ?? placeholders[index] else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: VirtualCamera.frameRate),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        // A copied camera frame carries color attachments the fixed description lacks, and a sample is only made when
        // the two match: describe the buffer itself then, or every real frame is dropped and only the placeholder shows.
        var description = formatDescription
        if !CMVideoFormatDescriptionMatchesImageBuffer(description, imageBuffer: image) {
            var own: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &own)
            if let own { description = own }
        }
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, dataReady: true,
                                                        makeDataReadyCallback: nil, refcon: nil, formatDescription: description,
                                                        sampleTiming: &timing, sampleBufferOut: &sample)
        guard status == noErr, let sample else {
            if !loggedSendFailure { loggedSendFailure = true; cameraLog.error("could not wrap a frame: \(status, privacy: .public)") }
            return
        }
        let hostNanos = UInt64(CMTimeGetSeconds(timing.presentationTimeStamp) * Double(NSEC_PER_SEC))
        sourceStream.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: hostNanos)
    }

    // MARK: Sink (the Mac app writes)

    func startSink(client: CMIOExtensionClient) {
        cameraLog.info("input stream started by pid \(client.pid, privacy: .public)")
        lock.withLock { sinkClient = client }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 1.0 / Double(VirtualCamera.frameRate * 2))
        t.setEventHandler { [weak self] in self?.consume() }
        t.resume()
        sinkTimer = t
    }

    func stopSink() {
        sinkTimer?.cancel()
        sinkTimer = nil
        lock.withLock { sinkClient = nil; latest = nil }
    }

    private func consume() {
        guard let client = lock.withLock({ sinkClient }) else { return }
        sinkStream.stream.consumeSampleBuffer(from: client) { [weak self] sample, sequence, _, _, error in
            if let error { cameraLog.error("reading the input failed: \(error.localizedDescription, privacy: .public)") }
            guard let self, let sample, let image = CMSampleBufferGetImageBuffer(sample) else { return }
            if self.lock.withLock({ self.latest == nil }) { cameraLog.info("first input frame") }
            if let fitted = self.fit(image) { self.lock.withLock { self.latest = (fitted, Date()) } }
            let output = CMIOExtensionScheduledOutput(sequenceNumber: sequence,
                                                      hostTimeInNanoseconds: UInt64(CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) * Double(NSEC_PER_SEC)))
            self.sinkStream.stream.notifyScheduledOutputChanged(output)
        }
    }

    /// The format an app chose (0: 720p, 1: 1080p). Fresh frames are refitted from now on.
    func setActiveFormat(_ index: Int) {
        lock.withLock { activeIndex = min(max(index, 0), sizes.count - 1); latest = nil }
    }
    var activeFormatIndex: Int { lock.withLock { activeIndex } }

    /// Any incoming picture becomes the active format's size, BGRA, letterboxed (never mirrored).
    /// Always a copy in this extension's own buffer, even when the size already matches: the incoming buffer belongs
    /// to the Mac app, and passing it on as is makes the apps that read the camera drop the frame.
    private func fit(_ image: CVPixelBuffer) -> CVPixelBuffer? {
        guard let pool = lock.withLock({ pools[activeIndex] }), let transfer else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out, VTPixelTransferSessionTransferImage(transfer, from: image, to: out) == noErr else { return nil }
        return out
    }
}

/// The stream apps read.
final class CameraStreamSource: NSObject, CMIOExtensionStreamSource, @unchecked Sendable {
    private(set) var stream: CMIOExtensionStream!
    private let streamFormats: [CMIOExtensionStreamFormat]
    private unowned let owner: CameraDeviceSource

    init(localizedName: String, streamID: UUID, formats: [CMIOExtensionStreamFormat], owner: CameraDeviceSource) {
        self.streamFormats = formats
        self.owner = owner
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .source, clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { streamFormats }

    var availableProperties: Set<CMIOExtensionProperty> { [.streamActiveFormatIndex, .streamFrameDuration] }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = owner.activeFormatIndex }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: VirtualCamera.frameRate) }
        return p
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
        if let i = streamProperties.activeFormatIndex { owner.setActiveFormat(i) }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool { true }

    func startStream() throws { owner.startSource() }

    func stopStream() throws { owner.stopSource() }
}

/// The stream the Mac app writes into.
final class CameraStreamSink: NSObject, CMIOExtensionStreamSource, @unchecked Sendable {
    private(set) var stream: CMIOExtensionStream!
    private let streamFormats: [CMIOExtensionStreamFormat]
    private unowned let owner: CameraDeviceSource
    private var client: CMIOExtensionClient?

    init(localizedName: String, streamID: UUID, formats: [CMIOExtensionStreamFormat], owner: CameraDeviceSource) {
        self.streamFormats = formats
        self.owner = owner
        super.init()
        stream = CMIOExtensionStream(localizedName: localizedName, streamID: streamID, direction: .sink, clockType: .hostTime, source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { streamFormats }

    var availableProperties: Set<CMIOExtensionProperty> {
        [.streamActiveFormatIndex, .streamFrameDuration, .streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup,
         .streamSinkBufferUnderrunCount, .streamSinkEndOfData]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { p.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { p.frameDuration = CMTime(value: 1, timescale: VirtualCamera.frameRate) }
        if properties.contains(.streamSinkBufferQueueSize) { p.sinkBufferQueueSize = 4 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { p.sinkBuffersRequiredForStartup = 1 }
        return p
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        cameraLog.info("input stream: client pid \(client.pid, privacy: .public) asks to start")
        self.client = client
        return true
    }

    func startStream() throws {
        guard let client else {
            cameraLog.error("input stream: start without a client")
            throw NSError(domain: "DeviceMirroring.Camera", code: 1)
        }
        owner.startSink(client: client)
    }

    func stopStream() throws { owner.stopSink() }
}

/// Publishes the device.
final class CameraProviderSource: NSObject, CMIOExtensionProviderSource, @unchecked Sendable {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: CameraDeviceSource!

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = CameraDeviceSource(localizedName: VirtualCamera.deviceName)
        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            cameraLog.error("could not add the device: \(error.localizedDescription, privacy: .public)")
        }
    }

    func connect(to client: CMIOExtensionClient) throws {}

    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let p = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { p.manufacturer = "Device Mirroring" }
        return p
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}
