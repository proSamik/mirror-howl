import CoreMedia
import CoreVideo
import Foundation
import os
import VideoToolbox
import MirrorKit

/// Hardware video encoder tuned for live mirroring: real time, low-latency rate control, no B-frames, a keyframe
/// every 2 seconds. HEVC when the hardware allows it (sharper at the same bit rate), else H.264. The screen is
/// encoded at native resolution (no scaling buffer, which also saves memory in the broadcast extension), with an
/// adaptive bit rate that drops when the network falls behind and climbs back when it keeps up.
/// The name is historical; it encodes HEVC too.
final class H264Encoder: @unchecked Sendable {
    struct Settings: Sendable {
        /// Frames larger than this on their long edge are scaled down first.
        var maxLongEdge: Int = 1920
        var bitRate: Int = 6_000_000
        var frameRate: Int = 30
        var keyframeSeconds: Double = 2
        /// Preferred codec; H.264 is used when HEVC cannot start.
        var codec: VideoCodec = .h264
        /// Lower the bit rate on drops, raise it again when the network keeps up.
        var adaptive = false
        var minBitRate = 4_000_000
        var maxBitRate = 20_000_000

        /// The screen: native resolution, HEVC, up to 60 fps, 16 Mbps adaptive between 4 and 20.
        static let screen = Settings(maxLongEdge: 4096, bitRate: 16_000_000, frameRate: 60, keyframeSeconds: 2,
                                     codec: .hevc, adaptive: true, minBitRate: 4_000_000, maxBitRate: 20_000_000)
    }

    let settings: Settings
    /// Called with the parameter sets before the first frame and whenever they change.
    var onConfig: (@Sendable (VideoConfig) -> Void)?
    /// Called with each encoded frame (length-prefixed NAL units).
    var onFrame: (@Sendable (VideoFrame) -> Void)?

    private let log = Logger(subsystem: "DeviceMirroring", category: "encoder")
    /// Guards the session state. Never taken by the output handler (CompleteFrames waits for it).
    private let lock = NSLock()
    /// Guards `lastParameterSets`, used from the output handler.
    private let outputLock = NSLock()
    private var session: VTCompressionSession?
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var sourceSize = CGSize.zero
    private var targetSize = CGSize.zero
    private var lastParameterSets: [Data] = []
    private var forceKeyframe = true
    private var lastEncodeTime: CMTime = .invalid
    private(set) var activeCodec: VideoCodec = .h264
    private var currentBitRate: Int
    private var lastDrop = Date.distantPast
    private var lastRaise = Date()

    init(settings: Settings = Settings()) {
        self.settings = settings
        self.currentBitRate = settings.bitRate
    }

    deinit { invalidate() }

    func requestKeyframe() { lock.withLock { forceKeyframe = true } }

    /// Sends the config again with the next keyframe, e.g. to a new connection or after switching cameras:
    /// the receiver can't decode anything until it has it.
    func resendConfig() {
        outputLock.withLock { lastParameterSets = [] }
        requestKeyframe()
    }

    /// The network dropped a frame: ask for a keyframe and, when adaptive, lower the bit rate by 20%.
    func reportDrop() {
        lock.withLock {
            forceKeyframe = true
            guard settings.adaptive, Date().timeIntervalSince(lastDrop) > 0.5 else { return }
            lastDrop = Date()
            setBitRateLocked(max(settings.minBitRate, currentBitRate * 4 / 5))
        }
    }

    /// UDP loss from the Mac, once a second: more than 2% lowers the bit rate by 20% (the Mac asks for keyframes itself).
    /// No drops for 5 s raises it by 10% (in `encode`).
    func reportLoss(percent: Double) {
        guard percent > 2 else { return }
        lock.withLock {
            guard settings.adaptive else { return }
            lastDrop = Date()
            setBitRateLocked(max(settings.minBitRate, currentBitRate * 4 / 5))
        }
    }

    private func setBitRateLocked(_ rate: Int) {
        guard rate != currentBitRate, let session else { currentBitRate = rate; return }
        currentBitRate = rate
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: rate as CFNumber)
        log.info("bit rate \(rate / 1000) kbps")
    }

    /// Encodes one frame at once. Frames that come faster than the frame rate are skipped.
    /// The timestamp sent with the frame is the capture time on this device's monotonic clock (µs), so the Mac can
    /// measure glass-to-glass latency; `pts` from the caller is not used.
    func encode(_ pixelBuffer: CVPixelBuffer, pts _: CMTime, orientation: DeviceOrientation) {
        let pts = CMTime(value: CMTimeValue(MonoClock.nowMicros()), timescale: 1_000_000)
        lock.lock()
        defer { lock.unlock() }
        if lastEncodeTime.isValid, CMTimeGetSeconds(CMTimeSubtract(pts, lastEncodeTime)) < 1.0 / Double(settings.frameRate) * 0.9 { return }
        lastEncodeTime = pts

        // Adaptive: 5 s without drops raises the bit rate by 10%.
        if settings.adaptive, currentBitRate < settings.maxBitRate, Date().timeIntervalSince(lastDrop) > 5, Date().timeIntervalSince(lastRaise) > 5 {
            lastRaise = Date()
            setBitRateLocked(min(settings.maxBitRate, currentBitRate * 11 / 10))
        }

        let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        if session == nil || size != sourceSize {
            guard setUp(source: size) else { return }
        }
        guard let session else { return }

        var input = pixelBuffer
        if targetSize != sourceSize, let transfer, let pool {
            var scaled: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &scaled)
            guard let scaled, VTPixelTransferSessionTransferImage(transfer, from: pixelBuffer, to: scaled) == noErr else { return }
            input = scaled
        }

        var props: [CFString: Any] = [:]
        if forceKeyframe { props[kVTEncodeFrameOptionKey_ForceKeyFrame] = true; forceKeyframe = false }
        let orientationByte = orientation
        VTCompressionSessionEncodeFrame(session, imageBuffer: input, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: props as CFDictionary, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
            self.handleOutput(sample, orientation: orientationByte)
        }
    }

    private func setUp(source: CGSize) -> Bool {
        invalidateLocked()
        sourceSize = source
        let long = max(source.width, source.height)
        let scale = long > CGFloat(settings.maxLongEdge) ? CGFloat(settings.maxLongEdge) / long : 1
        // Even dimensions for the encoder.
        targetSize = CGSize(width: (source.width * scale / 2).rounded(.down) * 2, height: (source.height * scale / 2).rounded(.down) * 2)
        if targetSize != source { log.info("scaling \(Int(source.width))x\(Int(source.height)) to \(Int(self.targetSize.width))x\(Int(self.targetSize.height))") }

        let order: [VideoCodec] = settings.codec == .hevc ? [.hevc, .h264] : [.h264]
        var made: VTCompressionSession?
        for codec in order {
            if let s = makeSession(codec: codec) { made = s; activeCodec = codec; break }
            log.error("\(codec == .hevc ? "HEVC" : "H.264", privacy: .public) encoder could not start; trying the next")
        }
        guard let s = made else { return false }
        session = s
        log.info("encoding \(self.activeCodec == .hevc ? "HEVC" : "H.264", privacy: .public) \(Int(self.targetSize.width))x\(Int(self.targetSize.height)) at \(self.settings.frameRate) fps, \(self.currentBitRate / 1000) kbps")

        if targetSize != sourceSize {
            var t: VTPixelTransferSession?
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &t)
            transfer = t
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: Int(targetSize.width),
                kCVPixelBufferHeightKey: Int(targetSize.height),
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any],
            ]
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary, attrs as CFDictionary, &p)
            pool = p
        }
        outputLock.withLock { lastParameterSets = [] }
        forceKeyframe = true
        return true
    }

    private func makeSession(codec: VideoCodec) -> VTCompressionSession? {
        let spec: [CFString: Any] = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true]
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(targetSize.width), height: Int32(targetSize.height),
                                                codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                                encoderSpecification: spec as CFDictionary, imageBufferAttributes: nil,
                                                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard status == noErr, let s else { return nil }
        let fps = settings.frameRate
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: settings.keyframeSeconds,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: Int(Double(fps) * settings.keyframeSeconds),
            kVTCompressionPropertyKey_AverageBitRate: currentBitRate,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            // Out as soon as encoded: no frame held back, speed over quality.
            kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
        ]
        // Some keys are not supported in low-latency mode; those calls fail harmlessly.
        for (k, v) in props { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        guard VTCompressionSessionPrepareToEncodeFrames(s) == noErr else { VTCompressionSessionInvalidate(s); return nil }
        return s
    }

    private func handleOutput(_ sample: CMSampleBuffer, orientation: DeviceOrientation) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let notSync = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false
        let isKeyframe = !notSync

        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sample) {
            let codec: VideoCodec = CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC ? .hevc : .h264
            let sets = Self.parameterSets(format, codec: codec)
            let changed = outputLock.withLock { () -> Bool in
                if sets != lastParameterSets { lastParameterSets = sets; return true }
                return false
            }
            if changed, !sets.isEmpty {
                let dims = CMVideoFormatDescriptionGetDimensions(format)
                onConfig?(VideoConfig(width: Int(dims.width), height: Int(dims.height), parameterSets: sets, codec: codec))
            }
        }

        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let length = CMBlockBufferGetDataLength(block)
        var data = Data(count: length)
        let copied = data.withUnsafeMutableBytes { raw -> OSStatus in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard copied == noErr else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        // The capture time in µs (see encode).
        let micros = pts.isValid ? UInt64(max(0, CMTimeConvertScale(pts, timescale: 1_000_000, method: .default).value)) : 0
        onFrame?(VideoFrame(ptsMicroseconds: micros, isKeyframe: isKeyframe, orientation: orientation, data: data))
    }

    /// Parameter sets (no start codes): H.264 SPS, PPS; HEVC VPS, SPS, PPS. VideoToolbox's output uses 4-byte NAL
    /// lengths, which is what the protocol expects.
    static func parameterSets(_ format: CMFormatDescription, codec: VideoCodec) -> [Data] {
        var count = 0
        if codec == .hevc {
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        } else {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
        }
        var sets: [Data] = []
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            let status = codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                     parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                     parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            if status == noErr, let ptr { sets.append(Data(bytes: ptr, count: size)) }
        }
        return sets
    }

    func invalidate() { lock.withLock { invalidateLocked() } }

    private func invalidateLocked() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
        transfer = nil
        pool = nil
    }
}
