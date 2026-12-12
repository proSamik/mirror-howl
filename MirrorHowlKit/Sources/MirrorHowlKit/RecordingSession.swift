import AVFoundation
import CoreMedia
import Foundation

/// What to record.
public struct RecordingOptions: Sendable, Equatable {
    public var mode: RecordingMode
    /// The device's own sound (iPhone and iPad: app audio from the broadcast; Android 10+: apps that allow capture).
    public var deviceSound: Bool
    /// The Mac's microphone (its current default input) as a voice-over. Demo only.
    public var microphone: Bool

    public init(mode: RecordingMode, deviceSound: Bool = false, microphone: Bool = false) {
        self.mode = mode
        self.deviceSound = deviceSound
        self.microphone = microphone && mode == .demo
    }

    public var hasAudio: Bool { deviceSound || microphone }
}

/// One recording of one device: takes what the mirror receives and writes the files.
///
/// Clean: the received encoded frames go to the writer as they are; the timeline is the device's clock, and its sound
/// (same clock) is mixed in. Demo: decoded pictures go through `DemoRecorder` (frame, touch marks, hardware encoder);
/// the timeline is the Mac's clock, the device's sound is moved onto it (arrival time), and the microphone joins.
///
/// A reconnect needs nothing special: the stream comes back on the same device clock, the writer holds the last
/// picture over the gap and the mixer fills the gap with silence. Thread-safe.
public final class RecordingSession: @unchecked Sendable {
    public let options: RecordingOptions
    public let writer: RecordingWriter
    public let demo: DemoRecorder?
    public let startedAt = Date()
    private let queue = DispatchQueue(label: "mirrorhowl.recording.session", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    // Only on `queue`.
    private var mixer: AudioMixer?
    private let deviceResampler = AudioResampler()
    private let micResampler = AudioResampler()
    /// Largest (device time − Mac time) seen: the device clock's offset, less the shortest network delay.
    private var deviceAhead: Int64?
    private var stopped = false
    public private(set) var deviceAudioFrames = 0
    public private(set) var microphoneBuffers = 0

    static let deviceSource = 0, micSource = 1

    /// `look` and `pixelsPerPoint` are needed for Demo.
    public init(options: RecordingOptions, deviceName: String, folder: URL, look: DemoDeviceLook?, pixelsPerPoint: Double,
                dark: Bool, date: Date = Date()) throws {
        self.options = options
        writer = RecordingWriter(mode: options.mode, folder: folder, base: RecordingNames.base(device: deviceName, date: date),
                                 withAudio: options.hasAudio)
        if options.mode == .demo {
            guard let look else { throw RecordingWriter.WriterError("No screen picture yet to record.") }
            demo = try DemoRecorder(look: look, pixelsPerPoint: pixelsPerPoint, dark: dark, writer: writer)
            if options.hasAudio { mixer = AudioMixer(startMicros: MonoClock.nowMicros()) }
        } else {
            demo = nil
        }
        if options.hasAudio {
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 0.1, repeating: 0.1)
            t.setEventHandler { [weak self] in self?.pullAudio(flush: false) }
            timer = t
            t.resume()
        }
    }

    /// Seconds since the start.
    public var elapsed: Double { Date().timeIntervalSince(startedAt) }

    // MARK: Inputs

    /// Clean: an encoded frame the mirror accepted (H264Decoder.onAccepted), with how to turn it upright.
    public func video(_ frame: VideoFrame, format: CMVideoFormatDescription, orientation: DeviceOrientation) {
        guard options.mode == .clean else { return }
        nonisolated(unsafe) let fmt = format
        let arrived = MonoClock.nowMicros()
        queue.async {
            guard !self.stopped else { return }
            self.noteDevice(pts: frame.ptsMicroseconds, arrived: arrived)
            if self.options.hasAudio, self.mixer == nil, frame.isKeyframe { self.mixer = AudioMixer(startMicros: frame.ptsMicroseconds) }
            self.writer.append(frame, format: fmt, orientation: orientation)
        }
    }

    /// Demo: a decoded picture.
    public func picture(_ pixelBuffer: CVPixelBuffer, orientation: DeviceOrientation) {
        demo?.update(picture: pixelBuffer, orientation: orientation)
    }

    /// Demo: the device turned.
    public func look(_ look: DemoDeviceLook) { demo?.update(look: look) }

    /// Demo: a touch from the window or an agent.
    public func touch(_ change: @escaping @Sendable (inout TouchMarks, UInt64) -> Void) { demo?.touch(change) }

    /// The device's sound.
    public func deviceAudio(_ frame: AudioFrame) {
        guard options.deviceSound else { return }
        let arrived = MonoClock.nowMicros()
        queue.async {
            guard !self.stopped else { return }
            self.noteDevice(pts: frame.ptsMicroseconds, arrived: arrived)
            guard self.mixer != nil, let ahead = self.deviceAhead else { return }
            let samples = self.deviceResampler.convert(s16le: frame.samples, sampleRate: frame.sampleRate, channels: frame.channels)
            // Demo runs on the Mac's clock: move the device's time over.
            let at = self.options.mode == .demo ? UInt64(max(0, Int64(frame.ptsMicroseconds) - ahead)) : frame.ptsMicroseconds
            self.mixer?.add(source: Self.deviceSource, micros: at, samples: samples)
            self.deviceAudioFrames += 1
        }
    }

    /// The Mac's microphone, `micros` on the Mac's monotonic clock.
    public func microphone(_ buffer: AVAudioPCMBuffer, micros: UInt64) {
        guard options.microphone else { return }
        nonisolated(unsafe) let b = buffer
        queue.async {
            guard !self.stopped, self.mixer != nil else { return }
            self.mixer?.add(source: Self.micSource, micros: micros, samples: self.micResampler.convert(b))
            self.microphoneBuffers += 1
        }
    }

    /// Ends the recording and finishes the files.
    public func stop() async -> RecordingResult {
        demo?.stop() // every picture is with the writer after this
        let end: UInt64? = queue.sync {
            stopped = true
            timer?.cancel()
            timer = nil
            let end = timelineNow()
            if let end { pullAudio(flush: true, now: end) }
            return end
        }
        return await writer.finish(endMicros: end)
    }

    // MARK: On the queue

    private func noteDevice(pts: UInt64, arrived: UInt64) {
        let ahead = Int64(bitPattern: pts &- arrived)
        if deviceAhead.map({ ahead > $0 }) ?? true { deviceAhead = ahead }
    }

    /// Now on the recording's clock (nil in Clean before anything arrived).
    private func timelineNow() -> UInt64? {
        let mac = MonoClock.nowMicros()
        if options.mode == .demo { return mac }
        return deviceAhead.map { UInt64(max(0, Int64(mac) + $0)) }
    }

    private func pullAudio(flush: Bool, now: UInt64? = nil) {
        guard var m = mixer, let t = now ?? timelineNow() else { return }
        let out = m.take(now: t, flush: flush)
        mixer = m
        writer.appendAudio(micros: out.micros, samples: out.samples)
    }
}

#if os(macOS)
/// The Mac's microphone for a Demo voice-over: the current default input, as it is set (nothing is changed).
public final class MicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let output = AVCaptureAudioDataOutput()
    private let queue = DispatchQueue(label: "mirrorhowl.recording.mic", qos: .userInitiated)
    private let onBuffer: @Sendable (AVAudioPCMBuffer, UInt64) -> Void
    public private(set) var deviceName: String?

    /// Whether the app may use the microphone (asks once if it was never asked).
    public static func allowed() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    public init(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void) throws {
        self.onBuffer = onBuffer
        super.init()
        guard let device = AVCaptureDevice.default(for: .audio) else { throw RecordingWriter.WriterError("This Mac has no microphone.") }
        deviceName = device.localizedName
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            throw RecordingWriter.WriterError("The microphone could not start.")
        }
        session.addInput(input)
        output.setSampleBufferDelegate(self, queue: queue)
        session.addOutput(output)
        session.commitConfiguration()
    }

    public func start() { queue.async { self.session.startRunning() } }
    public func stop() { queue.sync { self.session.stopRunning() } }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = Self.pcm(sampleBuffer) else { return }
        // The buffer's time is on the host clock; move it onto the monotonic clock the recording uses.
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let age = CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), pts))
        let now = MonoClock.nowMicros()
        let micros = age.isFinite && age > 0 && age < 5 ? now - UInt64(age * 1_000_000) : now
        onBuffer(buffer, micros)
    }

    static func pcm(_ sample: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let desc = CMSampleBufferGetFormatDescription(sample) else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: desc)
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sample))
        guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        buffer.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames),
                                                           into: buffer.mutableAudioBufferList) == noErr else { return nil }
        return buffer
    }
}
#endif
