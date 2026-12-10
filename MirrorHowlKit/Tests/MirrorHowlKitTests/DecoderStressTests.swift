#if os(macOS)
import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
@testable import MirrorHowlKit

/// The 89 s hang: a peer closing reset the decoder on the main thread, and VTDecompressionSessionInvalidate waited for
/// the remote decoder while holding the lock its output callback needed. Now reset never blocks.
@Suite("Decoder never blocks its caller")
struct DecoderStressTests {
    /// Real H.264 frames from VideoToolbox (config plus a keyframe and P-frames).
    static func encode(count: Int) throws -> (VideoConfig, [VideoFrame]) {
        final class Box: @unchecked Sendable { var samples: [CMSampleBuffer] = [] }
        let box = Box()
        var session: VTCompressionSession?
        VTCompressionSessionCreate(allocator: nil, width: 640, height: 360, codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                   imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                   compressionSessionOut: &session)
        let s = try #require(session)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        for i in 0..<count {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
            let buffer = try #require(pb)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(i * 8 % 255), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            VTCompressionSessionEncodeFrame(s, imageBuffer: buffer, presentationTimeStamp: CMTime(value: CMTimeValue(i), timescale: 30),
                                            duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
                if status == noErr, let sample { box.samples.append(sample) }
            }
        }
        VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(s)
        let first = try #require(box.samples.first)
        let format = try #require(CMSampleBufferGetFormatDescription(first))
        var sets: [Data] = []
        for i in 0..<2 {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                                                               parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            sets.append(Data(bytes: try #require(ptr), count: size))
        }
        let frames: [VideoFrame] = try box.samples.enumerated().map { i, sample in
            let block = try #require(CMSampleBufferGetDataBuffer(sample))
            var data = Data(count: CMBlockBufferGetDataLength(block))
            _ = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            let key = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
            return VideoFrame(ptsMicroseconds: UInt64(i) * 33_333, isKeyframe: key, data: data)
        }
        return (VideoConfig(width: 640, height: 360, parameterSets: sets, codec: .h264), frames)
    }

    @Test func decodesRealFrames() throws {
        let (config, frames) = try Self.encode(count: 10)
        let d = H264Decoder()
        let got = Counter()
        d.onDecoded = { _ in got.add() }
        d.configure(config)
        for f in frames { _ = d.decode(f) }
        d.drain()
        Thread.sleep(forTimeInterval: 0.2)
        #expect(got.value > 0)
        #expect(d.latestFrame != nil)
    }

    /// 100 attach/detach cycles (reset + configure) while another thread decodes: the caller's thread (standing in for
    /// the main thread) is never blocked for more than 100 ms by one call.
    @Test func resetWhileDecodingNeverBlocks() throws {
        let (config, frames) = try Self.encode(count: 30)
        let d = H264Decoder()
        d.onDecoded = { _ in }
        d.configure(config)
        let stop = Counter()
        let feeder = Thread {
            var i = 0
            while stop.value == 0 {
                let f = frames[i % frames.count]
                if !d.decode(f) { d.configure(config) }
                i += 1
                usleep(2_000)
            }
        }
        feeder.start()
        var worst = 0.0
        for _ in 0..<100 {
            let t0 = Date()
            d.reset()
            d.configure(config)
            _ = d.latestFrame
            _ = d.stats
            worst = max(worst, Date().timeIntervalSince(t0))
            usleep(3_000)
        }
        stop.add()
        d.drain()
        #expect(worst < 0.1, "a reset blocked for \(Int(worst * 1000)) ms")
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func add() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}
#endif
