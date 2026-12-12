import AVFoundation
import CoreMedia
import Foundation

/// The two ways to record a device.
public enum RecordingMode: String, Codable, Sendable, CaseIterable {
    /// The device's own screen at its native resolution, the received H.264 or HEVC written as it is (no re-encoding).
    case clean
    /// The screen inside the device frame, with taps shown and optional Mac microphone voice-over, encoded on the Mac.
    case demo

    public var title: String { self == .clean ? "Clean" : "Demo" }
    /// One line for menus.
    public var detail: String {
        self == .clean ? "Screen only, full quality" : "In the device frame, with taps"
    }
    public var fileExtension: String { self == .clean ? "mov" : "mp4" }
}

/// File names for recordings: `~/Movies/Mirror Howl/<device> <date> at <time>.mov`, then `... part 2.mov` for each
/// later segment (Clean mode starts a new file when the stream's format or orientation changes).
public enum RecordingNames {
    #if os(macOS)
    public static func folder() -> URL { folder(home: FileManager.default.homeDirectoryForCurrentUser) }
    #endif

    public static func folder(home: URL) -> URL {
        home.appendingPathComponent("Movies", isDirectory: true).appendingPathComponent("Mirror Howl", isDirectory: true)
    }

    /// "iPad Pro 2026-12-12 at 10.28.20" (no extension). Characters Finder cannot show (/ and :) become "-".
    public static func base(device: String, date: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        var name = device.trimmingCharacters(in: .whitespacesAndNewlines)
        name = String(name.map { $0 == "/" || $0 == ":" ? "-" : $0 })
        if name.isEmpty { name = "Device" }
        return "\(name) \(f.string(from: date))"
    }

    /// The file of segment `part` (1 for the first), not overwriting a file that exists.
    public static func url(base: String, part: Int, ext: String, in folder: URL,
                           exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        let stem = part > 1 ? "\(base) part \(part)" : base
        var url = folder.appendingPathComponent("\(stem).\(ext)")
        var n = 2
        while exists(url) {
            url = folder.appendingPathComponent("\(stem) (\(n)).\(ext)")
            n += 1
        }
        return url
    }
}

/// The finished recording: its files (one per segment) and length.
public struct RecordingResult: Sendable, Equatable {
    public var files: [URL]
    /// Seconds of video over all segments.
    public var duration: Double
    public var hasAudio: Bool
    /// Why it failed or ended early, if it did.
    public var error: String?

    public init(files: [URL], duration: Double, hasAudio: Bool, error: String? = nil) {
        self.files = files
        self.duration = duration
        self.hasAudio = hasAudio
        self.error = error
    }
}

/// Writes encoded video (H.264 or HEVC, AVCC) as it is, plus optional sound, into movie files with AVAssetWriter in
/// passthrough: no decoding or encoding of the picture, so it costs almost no CPU.
///
/// Segments: a movie track has one format and one rotation. When a frame comes with a different format description
/// (new parameter sets: a new size after the screen turned or the resolution changed) or a different orientation, the
/// current file is finished and the next segment starts at that frame, which must be a keyframe (frames before it are
/// skipped). Files are named by `RecordingNames` (`part 2`, `part 3`...).
///
/// Times are the stream's own clock in microseconds (the device's for Clean mode, the Mac's for Demo mode); sound runs
/// must use the same clock. Frames that do not move forward in time are dropped. When the writer cannot keep up a
/// frame is dropped and the next keyframe resumes (never a broken picture); a gap in the stream (a reconnect) simply
/// holds the last picture until the next frame.
///
/// Thread-safe: every call is queued on the writer's own serial queue.
public final class RecordingWriter: @unchecked Sendable {
    public let mode: RecordingMode
    public let folder: URL
    public let base: String
    public let withAudio: Bool
    /// AAC bit rate for the sound track.
    public var audioBitRate = 160_000

    private let queue = DispatchQueue(label: "mirrorhowl.recording.writer", qos: .userInitiated)
    // Only on `queue`.
    private var segment: Segment?
    private var finished: [URL] = []
    private var totalDuration: Double = 0
    private var waitingForKeyframe = true
    private var lastVideoMicros: UInt64?
    private var failure: String?
    private var done = false
    private var audioWritten = false
    private var droppedFrames = 0

    private struct Segment {
        let writer: AVAssetWriter
        let video: AVAssetWriterInput
        let audio: AVAssetWriterInput?
        let format: CMVideoFormatDescription
        let orientation: DeviceOrientation
        let startMicros: UInt64
        var lastMicros: UInt64
        var audioFormat: CMAudioFormatDescription?
        var nextAudioMicros: UInt64?
    }

    /// `base` from `RecordingNames.base`; the folder is created when the first file starts.
    public init(mode: RecordingMode, folder: URL, base: String, withAudio: Bool) {
        self.mode = mode
        self.folder = folder
        self.base = base
        self.withAudio = withAudio
    }

    /// The file being written now, if any.
    public var currentFile: URL? { queue.sync { segment?.writer.outputURL } }

    /// Frames dropped because the writer was busy or the stream skipped ahead.
    public var dropped: Int { queue.sync { droppedFrames } }

    /// One encoded frame and the stream's format at that frame. `orientation` is how the picture must be turned to
    /// look upright (it becomes the track's rotation).
    public func append(_ frame: VideoFrame, format: CMVideoFormatDescription, orientation: DeviceOrientation) {
        queue.async { self.appendVideo(frame, format: format, orientation: orientation) }
    }

    /// Interleaved Float samples at 48 kHz, 2 channels (an `AudioMixer`'s output), starting at `micros`.
    public func appendAudio(micros: UInt64, samples: [Float]) {
        guard withAudio, !samples.isEmpty else { return }
        queue.async { self.appendAudioNow(micros: micros, samples: samples) }
    }

    /// Ends the recording at `endMicros` (the last picture is held until then) and finishes the files.
    public func finish(endMicros: UInt64?) async -> RecordingResult {
        let pending: (AVAssetWriter, CMTime)? = queue.sync {
            done = true
            guard let s = segment else { return nil }
            segment = nil
            return close(s, endMicros: endMicros)
        }
        if let (writer, _) = pending { await Self.finishWriting(writer) }
        return queue.sync {
            if let (writer, _) = pending { collect(writer) }
            return RecordingResult(files: finished, duration: totalDuration, hasAudio: withAudio && audioWritten, error: failure)
        }
    }

    // MARK: On the queue

    private func appendVideo(_ frame: VideoFrame, format: CMVideoFormatDescription, orientation: DeviceOrientation) {
        guard !done, failure == nil else { return }
        if let last = lastVideoMicros, frame.ptsMicroseconds <= last { return }
        if let s = segment, !CMFormatDescriptionEqual(s.format, otherFormatDescription: format) || s.orientation != orientation {
            // A new size or rotation: this file ends here, the next one starts at this frame.
            segment = nil
            let (writer, _) = close(s, endMicros: frame.ptsMicroseconds)
            let group = DispatchGroup()
            group.enter()
            writer.finishWriting { group.leave() }
            group.wait()
            collect(writer)
            waitingForKeyframe = true
        }
        if waitingForKeyframe && !frame.isKeyframe { droppedFrames += 1; return }
        if segment == nil {
            guard let s = startSegment(format: format, orientation: orientation, at: frame.ptsMicroseconds) else { return }
            segment = s
        }
        guard var s = segment else { return }
        guard s.video.isReadyForMoreMediaData, let sample = Self.makeVideoSample(frame, format: format) else {
            droppedFrames += 1
            waitingForKeyframe = true // a missing frame would break the pictures after it
            return
        }
        guard s.video.append(sample) else { fail(s.writer); return }
        waitingForKeyframe = false
        lastVideoMicros = frame.ptsMicroseconds
        s.lastMicros = frame.ptsMicroseconds
        segment = s
    }

    private func appendAudioNow(micros: UInt64, samples: [Float]) {
        guard !done, failure == nil, var s = segment, let input = s.audio else { return }
        var start = micros
        var floats = samples
        // Sound from before this file's first picture belongs to no file: trim it.
        if start < s.startMicros {
            let skip = Int((s.startMicros - start) * 48_000 / 1_000_000) * 2
            guard skip < floats.count else { return }
            floats.removeFirst(skip)
            start = s.startMicros
        }
        // Runs must follow each other: skip what overlaps the last run.
        if let next = s.nextAudioMicros, start < next {
            let skip = Int((next - start) * 48_000 / 1_000_000) * 2
            guard skip < floats.count else { return }
            floats.removeFirst(skip)
            start = next
        }
        guard input.isReadyForMoreMediaData else { return }
        if s.audioFormat == nil { s.audioFormat = Self.makeFloatFormat() }
        guard let format = s.audioFormat, let sample = Self.makeAudioSample(floats, micros: start, format: format) else { return }
        guard input.append(sample) else { fail(s.writer); return }
        audioWritten = true
        s.nextAudioMicros = start + UInt64(floats.count / 2) * 1_000_000 / 48_000
        segment = s
    }

    private func startSegment(format: CMVideoFormatDescription, orientation: DeviceOrientation, at micros: UInt64) -> Segment? {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = RecordingNames.url(base: base, part: finished.count + 1, ext: mode.fileExtension, in: folder)
            let writer = try AVAssetWriter(outputURL: url, fileType: mode == .clean ? .mov : .mp4)
            writer.shouldOptimizeForNetworkUse = mode == .demo
            let video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
            video.expectsMediaDataInRealTime = true
            video.mediaTimeScale = 90_000
            let dims = CMVideoFormatDescriptionGetDimensions(format)
            video.transform = Self.transform(for: orientation, width: Double(dims.width), height: Double(dims.height))
            guard writer.canAdd(video) else { throw WriterError("The movie cannot take this video format.") }
            writer.add(video)
            var audio: AVAssetWriterInput?
            if withAudio {
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: audioBitRate,
                ])
                a.expectsMediaDataInRealTime = true
                if writer.canAdd(a) { writer.add(a); audio = a }
            }
            guard writer.startWriting() else { throw WriterError(writer.error?.localizedDescription ?? "The movie file could not start.") }
            writer.startSession(atSourceTime: Self.time(micros))
            return Segment(writer: writer, video: video, audio: audio, format: format, orientation: orientation,
                           startMicros: micros, lastMicros: micros)
        } catch {
            failure = error.localizedDescription
            return nil
        }
    }

    /// Ends the session of a segment; the caller finishes writing.
    private func close(_ s: Segment, endMicros: UInt64?) -> (AVAssetWriter, CMTime) {
        // Hold the last picture until the end, but at least one frame (1/60 s) past it so it is shown.
        let end = max(endMicros ?? 0, s.lastMicros + 16_667)
        s.video.markAsFinished()
        s.audio?.markAsFinished()
        let endTime = Self.time(end)
        if s.writer.status == .writing { s.writer.endSession(atSourceTime: endTime) }
        totalDuration += Double(end - s.startMicros) / 1_000_000
        return (s.writer, endTime)
    }

    private func collect(_ writer: AVAssetWriter) {
        if writer.status == .completed {
            finished.append(writer.outputURL)
        } else {
            failure = failure ?? writer.error?.localizedDescription ?? "The movie file could not be finished."
            try? FileManager.default.removeItem(at: writer.outputURL)
        }
    }

    private func fail(_ writer: AVAssetWriter) {
        failure = writer.error?.localizedDescription ?? "Writing the movie failed."
    }

    private static func finishWriting(_ writer: AVAssetWriter) async {
        nonisolated(unsafe) let w = writer
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in w.finishWriting { c.resume() } }
    }

    struct WriterError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    // MARK: Helpers

    static func time(_ micros: UInt64) -> CMTime { CMTime(value: CMTimeValue(micros), timescale: 1_000_000) }

    /// A frame as a sample for the movie, marked as a sync sample only when it is a keyframe (players seek to those).
    static func makeVideoSample(_ frame: VideoFrame, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        guard let sample = H264Decoder.makeSample(frame, format: format) else { return nil }
        if !frame.isKeyframe, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DependsOnOthers).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }

    /// The track rotation that shows a `width` x `height` picture upright, for how it must be turned.
    public static func transform(for orientation: DeviceOrientation, width: Double, height: Double) -> CGAffineTransform {
        switch orientation {
        case .up: return .identity
        case .down: return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: width, ty: height)
        case .right: return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: height, ty: 0) // 90 degrees clockwise
        case .left: return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: width) // 90 degrees counter-clockwise
        }
    }

    static func makeFloatFormat() -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2,
                                               mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &format)
        return format
    }

    /// A sample buffer of interleaved stereo Float samples at 48 kHz.
    static func makeAudioSample(_ samples: [Float], micros: UInt64, format: CMAudioFormatDescription) -> CMSampleBuffer? {
        let frames = samples.count / 2
        let bytes = frames * 8
        guard frames > 0 else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: bytes, flags: 0,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        let pts = CMTime(value: CMTimeValue(Int64(micros) * 48_000 / 1_000_000), timescale: 48_000)
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format,
                                                                  sampleCount: frames, presentationTimeStamp: pts,
                                                                  packetDescriptions: nil, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}
