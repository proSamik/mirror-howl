import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// A decoded picture that can cross threads. CVPixelBuffers are immutable once decoded.
public struct DecodedFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let orientation: DeviceOrientation
    public let receivedAt: Date
    /// Capture time on the device's clock (µs), from the frame.
    public var capturedMicros: UInt64 = 0
    /// A still frame sent again sharper (VideoFrame.isRefresh).
    public var isRefresh = false

    public init(pixelBuffer: CVPixelBuffer, orientation: DeviceOrientation, receivedAt: Date, capturedMicros: UInt64 = 0, isRefresh: Bool = false) {
        self.pixelBuffer = pixelBuffer
        self.orientation = orientation
        self.receivedAt = receivedAt
        self.capturedMicros = capturedMicros
        self.isRefresh = isRefresh
    }

    /// Size after applying the orientation.
    public var uprightSize: CGSize {
        CoordinateMapper.uprightSize(raw: CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer)),
                                     orientation: orientation)
    }
}

/// Decodes one H.264 or HEVC stream (screen or camera) with VideoToolbox and keeps the latest picture for screenshots.
///
/// Never blocks its callers: every VideoToolbox call (create, decode, invalidate) runs on the decoder's own serial
/// queue, and no lock is held during one. `VTDecompressionSessionInvalidate` waits synchronously for the remote decoder
/// process; done on the main thread under the lock (as before) it hung the Mac app for 89 s when a connection closed.
/// The lock only guards small state (format, counters, the latest frame), so the output callback can always take it.
public final class H264Decoder: @unchecked Sendable {
    private let lock = NSLock()
    private let vtQueue = DispatchQueue(label: "mirrorhowl.decoder", qos: .userInteractive)
    // Guarded by `lock`.
    private var format: CMVideoFormatDescription?
    private var waitingForKeyframe = true
    private var latest: DecodedFrame?
    /// Bumped by `reset`: decodes queued before it are skipped.
    private var generation = 0
    // Only on `vtQueue`.
    private var session: VTDecompressionSession?
    private var sessionFormat: CMVideoFormatDescription?

    /// Called on a decoding thread for every picture. Must not block (hop to the main queue asynchronously).
    public var onDecoded: (@Sendable (DecodedFrame) -> Void)?

    public init() {}

    // Guarded by `lock`.
    private var _onAccepted: (@Sendable (VideoFrame, CMVideoFormatDescription) -> Void)?
    /// Called on the caller's thread for every frame accepted for decoding (after its config, from a keyframe on), with
    /// the stream's format: a recording writes these encoded frames as they are. Can be set or cleared at any time.
    public var onAccepted: (@Sendable (VideoFrame, CMVideoFormatDescription) -> Void)? {
        get { lock.withLock { _onAccepted } }
        set { lock.withLock { _onAccepted = newValue } }
    }

    public var latestFrame: DecodedFrame? { lock.withLock { latest } }

    /// Forgets the stream. Returns at once; the old session is torn down on the decoder queue.
    public func reset() {
        lock.withLock {
            format = nil
            latest = nil
            waitingForKeyframe = true
            generation += 1
        }
        vtQueue.async { self.dropSession() }
    }

    /// Stream numbers for the Debug overlay.
    private var codec: VideoCodec = .h264
    private var lastDecodeMilliseconds: Double = 0
    private var framesIn = 0
    private var bytesIn = 0
    /// Counters for the Debug overlay (frames and bytes received so far).
    public var stats: (codec: VideoCodec, decodeMilliseconds: Double, frames: Int, bytes: Int) {
        lock.withLock { (codec, lastDecodeMilliseconds, framesIn, bytesIn) }
    }

    public func configure(_ config: VideoConfig) {
        guard let newFormat = Self.makeFormat(config.parameterSets, codec: config.codec) else { return }
        lock.withLock {
            codec = config.codec
            if let format, CMFormatDescriptionEqual(format, otherFormatDescription: newFormat) { return }
            format = newFormat
            waitingForKeyframe = true // a new format starts at its keyframe
        }
    }

    /// Returns false when the frame cannot be decoded yet (no config, or waiting for a keyframe): ask the sender for
    /// them. The decode itself runs later on the decoder queue.
    @discardableResult
    public func decode(_ frame: VideoFrame) -> Bool {
        let ticket: (CMVideoFormatDescription, Int, (@Sendable (VideoFrame, CMVideoFormatDescription) -> Void)?)? = lock.withLock {
            framesIn += 1
            bytesIn += frame.data.count
            guard let format, !(waitingForKeyframe && !frame.isKeyframe) else { return nil }
            waitingForKeyframe = false
            return (format, generation, _onAccepted)
        }
        guard let (format, gen, accepted) = ticket, !frame.data.isEmpty else { return false }
        accepted?(frame, format)
        vtQueue.async { [weak self] in self?.decodeOnQueue(frame, format: format, generation: gen) }
        return true
    }

    private func decodeOnQueue(_ frame: VideoFrame, format: CMVideoFormatDescription, generation gen: Int) {
        guard lock.withLock({ generation == gen }), let sample = Self.makeSample(frame, format: format) else { return } // reset since
        let orientation = frame.orientation
        let captured = frame.ptsMicroseconds
        let refresh = frame.isRefresh
        if let session, let sessionFormat, sessionFormat !== format,
           !VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: format) {
            dropSession()
        }
        if session == nil { createSession(format) }
        guard let session else { return }
        sessionFormat = format
        let started = Date()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            guard let self, status == noErr, let image else { return }
            let decoded = DecodedFrame(pixelBuffer: image, orientation: orientation, receivedAt: Date(), capturedMicros: captured, isRefresh: refresh)
            self.lock.withLock { self.latest = decoded }
            self.onDecoded?(decoded)
        }
        let ms = Date().timeIntervalSince(started) * 1000
        lock.withLock { lastDecodeMilliseconds = ms }
        if status == kVTInvalidSessionErr {
            // The Mac slept or the GPU changed: start again at the next keyframe.
            dropSession()
            lock.withLock { waitingForKeyframe = true }
        }
    }

    /// On `vtQueue`, no lock held.
    private func createSession(_ format: CMVideoFormatDescription) {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        let spec: [CFString: Any] = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true]
        var s: VTDecompressionSession?
        VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: spec as CFDictionary,
                                     imageBufferAttributes: attrs as CFDictionary, outputCallback: nil, decompressionSessionOut: &s)
        if let s { VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue) }
        session = s
        sessionFormat = format
    }

    /// On `vtQueue`, no lock held: invalidate waits for the remote decoder.
    private func dropSession() {
        guard let old = session else { return }
        session = nil
        sessionFormat = nil
        VTDecompressionSessionInvalidate(old)
    }

    /// Waits until queued work is done (tests).
    public func drain() { vtQueue.sync {} }

    public static func makeFormat(_ sets: [Data], codec: VideoCodec = .h264) -> CMVideoFormatDescription? {
        guard sets.count >= (codec == .hevc ? 3 : 2) else { return nil }
        let buffers = sets.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: max(1, d.count))
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0) }
        var format: CMVideoFormatDescription?
        let status: OSStatus
        if codec == .hevc {
            status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count,
                                                                         parameterSetPointers: pointers, parameterSetSizes: sets.map(\.count),
                                                                         nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        } else {
            status = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count,
                                                                         parameterSetPointers: pointers, parameterSetSizes: sets.map(\.count),
                                                                         nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        }
        return status == noErr ? format : nil
    }

    public static func makeSample(_ frame: VideoFrame, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        let length = frame.data.count
        guard length > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: length, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: length, flags: 0,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = frame.data.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length)
        }
        guard copied == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: CMTimeValue(frame.ptsMicroseconds), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        var size = length
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                  sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                  sampleSizeArray: &size, sampleBufferOut: &sample)
        return sample
    }

    /// Wraps a decoded picture for AVSampleBufferDisplayLayer, shown as soon as it is enqueued.
    public static func displaySample(for pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &format) == noErr,
              let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        if let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}

/// Holds the newest decoded frame until the main thread shows it. `put` returns true when the slot was empty
/// (a present must be scheduled); a frame put while one is waiting replaces it (the older one is dropped).
public final class LatestFrameSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: DecodedFrame?

    public init() {}

    public func put(_ f: DecodedFrame) -> Bool {
        lock.withLock { let wasEmpty = frame == nil; frame = f; return wasEmpty }
    }

    public func take() -> DecodedFrame? { lock.withLock { defer { frame = nil }; return frame } }
}
