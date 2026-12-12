import AVFoundation
import CoreMedia
import Foundation
import Testing
import VideoToolbox
@testable import MirrorHowlKit

// MARK: Device sound messages

@Test func audioFrameRoundTrip() throws {
    let samples = Data([1, 0, 2, 0, 0xFF, 0x7F, 0, 0x80])
    let frame = AudioFrame(ptsMicroseconds: 123_456_789, sampleRate: 48_000, channels: 2, samples: samples)
    let wire = frame.frame()
    #expect(wire.type == .audioFrame)
    #expect(wire.channel == .screen)
    let back = try AudioFrame(decoding: wire.payload)
    #expect(back == frame)
    #expect(back.frameCount == 2)
    #expect(AudioFrame(ptsMicroseconds: 0, sampleRate: 48_000, channels: 2, samples: Data(count: 4 * 480)).durationMicroseconds == 10_000)
}

@Test func audioFrameRejectsBadHeaders() {
    #expect(throws: ProtocolError.self) { try AudioFrame(decoding: Data([0, 1, 2])) }
    var bad = Data(count: 8)
    bad.appendUInt32(48_000)
    bad.append(0) // no channels
    bad.append(0)
    #expect(throws: ProtocolError.self) { try AudioFrame(decoding: bad) }
    var unknownFormat = Data(count: 8)
    unknownFormat.appendUInt32(48_000)
    unknownFormat.append(2)
    unknownFormat.append(9)
    #expect(throws: ProtocolError.self) { try AudioFrame(decoding: unknownFormat) }
}

@Test func audioMessagesAreNewTypesAndJSON() throws {
    #expect(MessageType(rawValue: 0x12) == .audioFrame)
    #expect(MessageType(rawValue: 0x13) == .audioCommand)
    #expect(MessageType(rawValue: 0x14) == .audioStatus)
    let cmd = Frame.json(.audioCommand, AudioCommand(on: true), channel: .screen)
    #expect(String(decoding: cmd.payload, as: UTF8.self) == #"{"on":true}"#)
    let status = try Frame.json(.audioStatus, AudioStatus(on: false, error: "No permission")).decodeJSON(AudioStatus.self)
    #expect(status == AudioStatus(on: false, error: "No permission"))
    // A Hello from an older app has no features: the Mac must not ask it for sound.
    let old = try JSONDecoder().decode(Hello.self, from: Data(#"{"protocolVersion":1,"deviceId":"d","deviceName":"n","token":"t","role":"broadcast"}"#.utf8))
    #expect(old.features?.contains(MirrorProtocol.featureDeviceAudio) != true)
}

@Test func olderParsersSkipAudioOnlyAfterTrust() throws {
    // An audio frame arriving at a Mac build without it would be skipped once trusted; here the type is known.
    var parser = FrameParser()
    let frames = try parser.append(AudioFrame(ptsMicroseconds: 1, sampleRate: 44_100, channels: 1, samples: Data(count: 4)).frame().encoded())
    #expect(frames.count == 1 && frames[0].type == .audioFrame)
}

// MARK: PCM conversion (ReplayKit's app audio)

@Test func pcmBigEndianInt16IsSwapped() {
    // Two stereo frames, big-endian: L=1, R=-2, L=256, R=32767.
    let be = Data([0x00, 0x01, 0xFF, 0xFE, 0x01, 0x00, 0x7F, 0xFF])
    let out = PCMConvert.s16le([be], layout: .init(channels: 2, bitsPerChannel: 16, isFloat: false, isBigEndian: true, isNonInterleaved: false))
    #expect(out == Data([0x01, 0x00, 0xFE, 0xFF, 0x00, 0x01, 0xFF, 0x7F]))
}

@Test func pcmFloatNonInterleavedIsInterleaved() {
    func floats(_ v: [Float]) -> Data { v.withUnsafeBytes { Data($0) } }
    let left = floats([1, 0, -1])
    let right = floats([0.5, -0.5, 2]) // 2 clips
    let out = PCMConvert.s16le([left, right], layout: .init(channels: 2, bitsPerChannel: 32, formatFlags: 1 | 32))!
    let values = out.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    #expect(values == [32767, 16384, 0, -16384, -32767, 32767])
}

@Test func pcmDropsExtraChannelsAndRejectsUnknown() {
    let six = Data((0..<12).map { UInt8($0) }) // one frame of 6 channels, s16le
    let out = PCMConvert.s16le([six], layout: .init(channels: 6, bitsPerChannel: 16, formatFlags: 0))
    #expect(out == Data([0, 1, 2, 3]))
    #expect(PCMConvert.s16le([six], layout: .init(channels: 2, bitsPerChannel: 24, formatFlags: 0)) == nil)
    #expect(PCMConvert.s16le([], layout: .init(channels: 2, bitsPerChannel: 16, formatFlags: 0)) == nil)
}

// MARK: Mixer

@Test func mixerPlacesRunsByTimeAndFillsSilence() {
    var m = AudioMixer(sampleRate: 1000, channels: 1, startMicros: 1_000_000, holdBackMicros: 0, snapMicros: 0)
    m.add(source: 0, micros: 1_002_000, samples: [0.5, 0.5]) // positions 2 and 3
    let out = m.take(now: 1_006_000)
    #expect(out.micros == 1_000_000)
    #expect(out.samples == [0, 0, 0.5, 0.5, 0, 0])
    #expect(m.emittedFrames == 6)
}

@Test func mixerSumsSourcesAndClamps() {
    var m = AudioMixer(sampleRate: 1000, channels: 1, startMicros: 0, holdBackMicros: 0)
    m.add(source: 0, micros: 0, samples: [0.25, 0.75, -0.9])
    m.add(source: 1, micros: 0, samples: [0.25, 0.75, -0.9])
    #expect(m.take(now: 3_000).samples == [0.5, 1, -1])
}

@Test func mixerSnapsJitterAndDropsLateSamples() {
    var m = AudioMixer(sampleRate: 1000, channels: 1, startMicros: 0, holdBackMicros: 0, snapMicros: 5_000)
    m.add(source: 0, micros: 0, samples: [0.1, 0.1, 0.1])
    m.add(source: 0, micros: 4_000, samples: [0.2, 0.2]) // 1 ms of jitter: continues at position 3
    var out = m.take(now: 5_000)
    #expect(out.samples == [0.1, 0.1, 0.1, 0.2, 0.2])
    m.add(source: 1, micros: 3_000, samples: [3, 3, 3]) // positions 3, 4 already out
    #expect(m.lateFrames == 2)
    out = m.take(now: 6_000)
    #expect(out.micros == 5_000)
    #expect(out.samples == [1]) // 3 clamped to 1
}

@Test func mixerHoldsBackAndFlushes() {
    var m = AudioMixer(sampleRate: 1000, channels: 2, startMicros: 0, holdBackMicros: 2_000)
    m.add(source: 0, micros: 0, samples: [0.1, 0.2, 0.3, 0.4])
    #expect(m.take(now: 1_500).samples.isEmpty)
    #expect(m.take(now: 3_000).samples == [0.1, 0.2])
    #expect(m.take(now: 3_000, flush: true).samples == [0.3, 0.4, 0, 0])
}

@Test func mixerIgnoresClockJumps() {
    var m = AudioMixer(sampleRate: 1000, channels: 1, startMicros: 0, holdBackMicros: 0)
    m.add(source: 0, micros: 60_000_000, samples: [1])
    #expect(m.take(now: 2_000).samples == [0, 0])
}

// MARK: Resampler

@Test func resamplerMakesStereo48k() {
    let r = AudioResampler()
    // 0.1 s of mono 44.1 kHz.
    var pcm = Data()
    for i in 0..<4410 {
        let v = Int16(10_000 * sin(Double(i) * 2 * .pi * 440 / 44_100))
        pcm.append(UInt8(truncatingIfNeeded: v)); pcm.append(UInt8(truncatingIfNeeded: v >> 8))
    }
    var out = r.convert(s16le: pcm, sampleRate: 44_100, channels: 1)
    out += r.convert(s16le: pcm, sampleRate: 44_100, channels: 1)
    let frames = out.count / 2
    #expect(frames > 8_500 && frames <= 9_600) // about 0.2 s at 48 kHz (the converter keeps about 13 ms back)
    let peak = out.map(abs).max() ?? 0
    #expect(peak > 0.2 && peak < 0.4)
    // Both channels carry the sound.
    let right = stride(from: 1, to: out.count, by: 2).map { abs(out[$0]) }.max() ?? 0
    #expect(right > 0.2)
}

// MARK: Names

@Test func recordingNames() {
    let date = Date(timeIntervalSince1970: 1_797_000_000) // 2026-12-12 ...
    let base = RecordingNames.base(device: "Samik's iPad: Pro/11", date: date, timeZone: TimeZone(identifier: "UTC")!)
    #expect(base.hasPrefix("Samik's iPad- Pro-11 2026-"))
    #expect(base.contains(" at "))
    let folder = URL(fileURLWithPath: "/tmp/x")
    #expect(RecordingNames.url(base: "A", part: 1, ext: "mov", in: folder, exists: { _ in false }).lastPathComponent == "A.mov")
    #expect(RecordingNames.url(base: "A", part: 2, ext: "mp4", in: folder, exists: { _ in false }).lastPathComponent == "A part 2.mp4")
    let taken: Set<String> = ["A.mov", "A (2).mov"]
    #expect(RecordingNames.url(base: "A", part: 1, ext: "mov", in: folder, exists: { taken.contains($0.lastPathComponent) }).lastPathComponent == "A (3).mov")
    #expect(RecordingNames.folder(home: URL(fileURLWithPath: "/Users/me")).path == "/Users/me/Movies/Mirror Howl")
}

@Test func trackTransformsTurnThePictureUpright() {
    let w = 1000.0, h = 600.0
    func size(_ o: DeviceOrientation) -> CGSize {
        CGRect(x: 0, y: 0, width: w, height: h).applying(RecordingWriter.transform(for: o, width: w, height: h)).size
    }
    #expect(size(.up) == CGSize(width: w, height: h))
    #expect(size(.down) == CGSize(width: w, height: h))
    #expect(size(.left) == CGSize(width: h, height: w))
    #expect(size(.right) == CGSize(width: h, height: w))
    // The rotated picture stays at the origin.
    for o in DeviceOrientation.allCases {
        let r = CGRect(x: 0, y: 0, width: w, height: h).applying(RecordingWriter.transform(for: o, width: w, height: h))
        #expect(abs(r.minX) < 0.001 && abs(r.minY) < 0.001)
    }
    // Clockwise: the top left corner goes to the top right.
    let p = CGPoint(x: 0, y: 0).applying(RecordingWriter.transform(for: .right, width: w, height: h))
    #expect(p == CGPoint(x: h, y: 0))
}

// MARK: Writer (real files)

/// Encodes `count` frames of a moving picture with VideoToolbox, like a device would.
func encodeTestFrames(width: Int, height: Int, codec: VideoCodec, count: Int, startMicros: UInt64, fps: Double = 30,
                      keyframeEvery: Int = 15) throws -> [(VideoFrame, CMVideoFormatDescription)] {
    final class Box: @unchecked Sendable { var out: [(VideoFrame, CMVideoFormatDescription)] = [] }
    let box = Box()
    var session: VTCompressionSession?
    let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                                            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                            outputCallback: nil, refcon: nil, compressionSessionOut: &session)
    guard status == noErr, let session else { throw RecordingWriter.WriterError("no encoder \(status)") }
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: keyframeEvery as CFNumber)
    for i in 0..<count {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
        guard let pb else { continue }
        CVPixelBufferLockBaseAddress(pb, [])
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<height { for x in 0..<width { let o = y * row + x * 4; base[o] = UInt8((x + i * 8) & 255); base[o + 1] = UInt8(y & 255); base[o + 2] = 128; base[o + 3] = 255 } }
        CVPixelBufferUnlockBaseAddress(pb, [])
        let micros = startMicros + UInt64(Double(i) * 1_000_000 / fps)
        VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: CMTime(value: CMTimeValue(micros), timescale: 1_000_000),
                                        duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { status, _, sample in
            guard status == noErr, let sample, let format = CMSampleBufferGetFormatDescription(sample),
                  let block = CMSampleBufferGetDataBuffer(sample) else { return }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
            let data = Data(bytes: pointer!, count: length)
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
            let key = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let us = UInt64(CMTimeConvertScale(pts, timescale: 1_000_000, method: .default).value)
            box.out.append((VideoFrame(ptsMicroseconds: us, isKeyframe: key, data: data), format))
        }
    }
    VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    VTCompressionSessionInvalidate(session)
    return box.out
}

func scratchFolder() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mh-rec-\(UUID().uuidString)", isDirectory: true)
    return url
}

/// Codec, size (after the track's rotation), duration and audio of a movie file.
func probe(_ url: URL) async throws -> (codec: FourCharCode, size: CGSize, duration: Double, audioTracks: Int, frames: Int, syncFrames: Int) {
    let asset = AVURLAsset(url: url)
    let video = try await asset.loadTracks(withMediaType: .video)
    let audio = try await asset.loadTracks(withMediaType: .audio)
    let track = try #require(video.first)
    let (natural, transform, formats) = try await track.load(.naturalSize, .preferredTransform, .formatDescriptions)
    let size = CGRect(origin: .zero, size: natural).applying(transform).size
    let duration = try await asset.load(.duration).seconds
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    reader.add(output)
    reader.startReading()
    var frames = 0, sync = 0
    while let s = output.copyNextSampleBuffer() { frames += CMSampleBufferGetNumSamples(s) }
    // Sync samples as the file's sample table has them (a reader buffer can hold several samples).
    if let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() {
        repeat { if cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue { sync += 1 } } while cursor.stepInDecodeOrder(byCount: 1) == 1
    }
    return (CMFormatDescriptionGetMediaSubType(formats[0]), CGSize(width: abs(size.width), height: abs(size.height)), duration, audio.count, frames, sync)
}

@Test func writerPassesHEVCThroughWithSound() async throws {
    let folder = scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let start: UInt64 = 5_000_000_000
    let frames = try encodeTestFrames(width: 320, height: 640, codec: .hevc, count: 60, startMicros: start)
    #expect(frames.count == 60)
    let writer = RecordingWriter(mode: .clean, folder: folder, base: "Test iPad", withAudio: true)
    var mixer = AudioMixer(startMicros: start, holdBackMicros: 0)
    for (i, (frame, format)) in frames.enumerated() {
        writer.append(frame, format: format, orientation: .up)
        // A 440 Hz tone, 1/30 s per video frame.
        let t0 = frame.ptsMicroseconds
        let n = 1600
        var s = [Float](repeating: 0, count: n * 2)
        for k in 0..<n { let v = Float(0.3 * sin(Double(i * n + k) * 2 * .pi * 440 / 48_000)); s[2 * k] = v; s[2 * k + 1] = v }
        mixer.add(source: 0, micros: t0, samples: s)
        let out = mixer.take(now: t0)
        writer.appendAudio(micros: out.micros, samples: out.samples)
    }
    let result = await writer.finish(endMicros: start + 2_000_000)
    #expect(result.error == nil)
    #expect(result.files.count == 1)
    #expect(result.hasAudio)
    #expect(abs(result.duration - 2.0) < 0.01)
    let url = try #require(result.files.first)
    #expect(url.lastPathComponent == "Test iPad.mov")
    let p = try await probe(url)
    #expect(p.codec == kCMVideoCodecType_HEVC)
    #expect(p.size == CGSize(width: 320, height: 640))
    #expect(p.frames == 60) // every frame kept, none re-encoded
    // Only keyframes are sync samples (every 15th frame here), so players seek to a picture they can decode.
    #expect(p.syncFrames == frames.filter { $0.0.isKeyframe }.count)
    #expect(p.syncFrames < 10)
    #expect(p.audioTracks == 1)
    #expect(abs(p.duration - 2.0) < 0.1)
}

@Test func writerStartsANewSegmentWhenTheFormatChanges() async throws {
    let folder = scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let portrait = try encodeTestFrames(width: 240, height: 480, codec: .h264, count: 30, startMicros: 1_000_000)
    // The screen turned: a new size from 2 s on.
    let landscape = try encodeTestFrames(width: 480, height: 240, codec: .h264, count: 30, startMicros: 2_000_000)
    let writer = RecordingWriter(mode: .clean, folder: folder, base: "Phone", withAudio: false)
    for (f, fmt) in portrait { writer.append(f, format: fmt, orientation: .up) }
    for (f, fmt) in landscape { writer.append(f, format: fmt, orientation: .up) }
    let result = await writer.finish(endMicros: 3_000_000)
    #expect(result.error == nil)
    #expect(result.files.map(\.lastPathComponent) == ["Phone.mov", "Phone part 2.mov"])
    #expect(!result.hasAudio)
    #expect(abs(result.duration - 2.0) < 0.01)
    let a = try await probe(result.files[0]), b = try await probe(result.files[1])
    #expect(a.codec == kCMVideoCodecType_H264 && a.size == CGSize(width: 240, height: 480) && a.audioTracks == 0)
    #expect(b.size == CGSize(width: 480, height: 240))
    #expect(abs(a.duration - 1.0) < 0.05)
}

@Test func writerRotatesTheTrackAndSplitsOnOrientation() async throws {
    let folder = scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let frames = try encodeTestFrames(width: 480, height: 240, codec: .h264, count: 30, startMicros: 0, keyframeEvery: 10)
    let writer = RecordingWriter(mode: .clean, folder: folder, base: "Tab", withAudio: false)
    for (i, (f, fmt)) in frames.enumerated() { writer.append(f, format: fmt, orientation: i < 15 ? .right : .up) }
    let result = await writer.finish(endMicros: nil)
    #expect(result.files.count == 2)
    let a = try await probe(result.files[0]), b = try await probe(result.files[1])
    #expect(a.size == CGSize(width: 240, height: 480)) // turned upright
    #expect(b.size == CGSize(width: 480, height: 240))
    // The second file starts at the first keyframe after the turn (frame 20): frames 15 to 19 are skipped.
    #expect(b.frames == 10)
    #expect(writer.dropped == 5)
}

@Test func writerSkipsUntilTheFirstKeyframeAndHoldsTheLastPicture() async throws {
    let folder = scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let frames = try encodeTestFrames(width: 160, height: 160, codec: .h264, count: 20, startMicros: 0, keyframeEvery: 10)
    let writer = RecordingWriter(mode: .clean, folder: folder, base: "Gap", withAudio: false)
    // Joined mid-stream: frames 1 to 9 cannot be shown, recording starts at frame 10's keyframe.
    for (f, fmt) in frames.dropFirst() { writer.append(f, format: fmt, orientation: .up) }
    // A frame from the past (a resent one) is ignored.
    writer.append(frames[3].0, format: frames[3].1, orientation: .up)
    // The stream stopped for a while (a reconnect): the last picture stays until the end.
    let result = await writer.finish(endMicros: 3_000_000)
    let p = try await probe(try #require(result.files.first))
    #expect(p.frames == 10)
    #expect(abs(p.duration - (3.0 - 10.0 / 30)) < 0.05)
}

@Test func writerWithNoFramesMakesNoFile() async throws {
    let folder = scratchFolder()
    let writer = RecordingWriter(mode: .demo, folder: folder, base: "Empty", withAudio: true)
    writer.appendAudio(micros: 0, samples: [0, 0])
    let result = await writer.finish(endMicros: 1_000_000)
    #expect(result.files.isEmpty)
    #expect(result.duration == 0)
    #expect(!FileManager.default.fileExists(atPath: folder.path))
}

// MARK: Session

@Test func cleanSessionWritesDeviceVideoAndSound() async throws {
    let folder = scratchFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let start: UInt64 = 900_000_000_000 // a device clock far from the Mac's
    let frames = try encodeTestFrames(width: 320, height: 480, codec: .h264, count: 45, startMicros: start)
    let session = try RecordingSession(options: RecordingOptions(mode: .clean, deviceSound: true, microphone: true),
                                       deviceName: "Phone", folder: folder, look: nil, pixelsPerPoint: 1, dark: false)
    #expect(!session.options.microphone) // the microphone is for Demo only
    for (i, (frame, format)) in frames.enumerated() {
        session.video(frame, format: format, orientation: .up)
        // 1/30 s of 44.1 kHz stereo device sound per frame (ReplayKit's rate).
        var pcm = Data()
        for k in 0..<1470 {
            let v = Int16(8000 * sin(Double(i * 1470 + k) * 2 * .pi * 300 / 44_100))
            for _ in 0..<2 { pcm.append(UInt8(truncatingIfNeeded: v)); pcm.append(UInt8(truncatingIfNeeded: v >> 8)) }
        }
        session.deviceAudio(AudioFrame(ptsMicroseconds: frame.ptsMicroseconds, sampleRate: 44_100, channels: 2, samples: pcm))
    }
    let result = await session.stop()
    #expect(result.error == nil)
    #expect(result.hasAudio)
    #expect(session.deviceAudioFrames == 45)
    let p = try await probe(try #require(result.files.first))
    #expect(p.audioTracks == 1 && p.frames == 45)
    // Ends at the device's "now" (estimated from arrival times): at least the 1.5 s of frames.
    #expect(p.duration >= 1.45)
}

// MARK: MCP tools

private actor RecordingHub: DeviceHub {
    var started: (RecordingMode?, Bool?)?
    func listDevices() async -> [DeviceSummary] { [] }
    func screenshot(deviceId: String?, maxWidth: Int?) async throws -> Screenshot { throw HubError.noDevice }
    func cameraFrame(deviceId: String?, maxWidth: Int?) async throws -> Data { throw HubError.noDevice }
    func control(deviceId: String?) async throws -> DeviceControl { throw HubError.noDevice }
    func startScreenShare(deviceId: String?) async throws -> String { "" }
    func stopScreenShare(deviceId: String?) async throws -> String { "" }
    func setCamera(deviceId: String?, on: Bool, position: CameraPosition?) async throws -> String { "" }
    func sendFile(deviceId: String?, path: String?, name: String?, data: Data?) async throws -> String { "" }
    func receivedFiles() async -> [ReceivedFileInfo] { [] }
    func cameraCapabilities(deviceId: String?) async throws -> CameraCapabilities { throw HubError.noDevice }
    func setCameraSettings(deviceId: String?, settings: CameraSettings) async throws -> CameraCapabilities { throw HubError.noDevice }
    func startRecording(deviceId: String?, mode: RecordingMode?, sound: Bool?) async throws -> RecordingInfo {
        started = (mode, sound)
        return RecordingInfo(deviceId: deviceId ?? "d1", mode: mode ?? .clean, sound: sound ?? false, microphone: false, recording: true,
                             path: "/Users/me/Movies/Mirror Howl/iPad.mov", durationSeconds: 0)
    }
    func stopRecording(deviceId: String?) async throws -> RecordingInfo {
        RecordingInfo(deviceId: "d1", mode: .demo, sound: true, microphone: false, recording: false, path: "/m/a.mp4",
                      paths: ["/m/a.mp4"], durationSeconds: 12.5)
    }
}

@Test func recordingToolsPassModeAndSoundAndReturnThePath() async throws {
    let hub = RecordingHub()
    let box = AgentToolbox(hub: hub)
    let start = await box.call("start_recording", arguments: ["mode": "demo", "sound": true, "device_id": "d1"])
    guard case .text(let s) = start.content.first else { Issue.record("text"); return }
    #expect(s.contains("Mirror Howl/iPad.mov") && s.contains("\"recording\" : true"))
    let started = await hub.started
    #expect(started?.0 == .demo && started?.1 == true)
    let stop = await box.call("stop_recording", arguments: [:])
    guard case .text(let t) = stop.content.first else { Issue.record("text"); return }
    #expect(t.contains("\"durationSeconds\" : 12.5") && t.contains("/m/a.mp4"))
    let bad = await box.call("start_recording", arguments: ["mode": "fancy"])
    #expect(bad.isError)
}

@Test func recordingToolsOnAHubWithoutRecording() async {
    let box = AgentToolbox(hub: EmptyHub())
    let r = await box.call("stop_recording", arguments: [:])
    #expect(r.isError)
}
