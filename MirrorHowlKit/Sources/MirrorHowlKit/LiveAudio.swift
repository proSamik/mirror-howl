import AVFAudio
import Foundation
import os

/// A small jitter buffer for the device's sound played live on the Mac. Pure logic, no audio APIs: interleaved Float
/// samples at one rate and channel count go in as they arrive from the network and come out at the speaker's pace.
///
/// - It starts playing once `targetFrames` are waiting (priming), so ordinary network jitter does not cause gaps.
/// - When more than `targetFrames + slackFrames` wait (a burst after a stall, or the device's clock running a little
///   fast), the oldest samples are dropped down to the target: sound stays close to the picture instead of drifting.
/// - The target follows the network: the longest recent wait between runs (`noteArrival`) plus one speaker buffer, so
///   it is as small as the jitter allows. Running dry outputs silence and primes again, and raises the target a little
///   more (up to `maxTargetFrames`); a calm while lowers it again.
/// - Every sample keeps the device's time (`headMicros`), so the Mac can measure how late the sound is.
public struct JitterBuffer: Sendable {
    public let sampleRate: Int
    public let channels: Int
    public var minTargetFrames: Int
    public var maxTargetFrames: Int
    public var slackFrames: Int
    public private(set) var targetFrames: Int
    /// Volume, 0...1, applied as the samples come out.
    public var gain: Float = 1

    private var ring: [Float]
    private var readFrame = 0
    public private(set) var count = 0
    /// The device's time of the oldest waiting sample (µs), nil when empty.
    public private(set) var headMicros: UInt64?
    public private(set) var playing = false
    public private(set) var underruns = 0
    public private(set) var droppedFrames = 0
    /// Frames played since the last underrun or easing (lowers the extra room after a calm while).
    private var calmFrames = 0
    /// Longest recent wait between runs, frames, slowly forgotten (the jitter the target must cover).
    private var gapPeakFrames = 0.0
    /// Extra room after underruns, frames.
    private var boostFrames = 0
    /// The speaker's pull size, frames (the most one `pull` asked for).
    private var pullFrames = 0
    /// Frames left in the short fade-in after a start or a drop (no click).
    private var fadeLeft = 0
    private static let fadeFrames = 96

    public var capacityFrames: Int { ring.count / channels }

    public init(sampleRate: Int = 48_000, channels: Int = 2, targetMilliseconds: Int = 50, minMilliseconds: Int = 40,
                maxMilliseconds: Int = 160, slackMilliseconds: Int = 40, capacityMilliseconds: Int = 1000) {
        self.sampleRate = sampleRate
        self.channels = channels
        let f = { (ms: Int) in ms * sampleRate / 1000 }
        targetFrames = f(targetMilliseconds)
        minTargetFrames = f(minMilliseconds)
        maxTargetFrames = f(maxMilliseconds)
        slackFrames = f(slackMilliseconds)
        ring = [Float](repeating: 0, count: max(f(capacityMilliseconds), f(maxMilliseconds) * 2) * channels)
    }

    public var bufferedMilliseconds: Double { Double(count) * 1000 / Double(sampleRate) }
    public var targetMilliseconds: Double { Double(targetFrames) * 1000 / Double(sampleRate) }

    private func duration(_ frames: Int) -> UInt64 { UInt64(frames) * 1_000_000 / UInt64(sampleRate) }

    /// Adds a run of interleaved samples whose first sample was captured at `micros` (the device's clock).
    public mutating func push(_ samples: UnsafeBufferPointer<Float>, micros: UInt64) {
        var frames = samples.count / channels
        guard frames > 0 else { return }
        var src = 0
        if frames > capacityFrames { // longer than the whole ring: keep the newest part
            src = (frames - capacityFrames) * channels
            frames = capacityFrames
        }
        let free = capacityFrames - count
        if frames > free { drop(frames - free) }
        if count == 0 { headMicros = micros + duration(src / channels) }
        let cap = capacityFrames
        var write = (readFrame + count) % cap
        for f in 0..<frames {
            let o = write * channels
            for c in 0..<channels { ring[o + c] = samples[src + f * channels + c] }
            write += 1
            if write == cap { write = 0 }
        }
        count += frames
    }

    public mutating func push(_ samples: [Float], micros: UInt64) {
        samples.withUnsafeBufferPointer { push($0, micros: micros) }
    }

    /// Throws away the oldest `frames`.
    private mutating func drop(_ frames: Int) {
        let n = min(frames, count)
        guard n > 0 else { return }
        readFrame = (readFrame + n) % capacityFrames
        count -= n
        droppedFrames += n
        headMicros = count > 0 ? headMicros.map { $0 + duration(n) } : nil
        fadeLeft = Self.fadeFrames
    }

    /// A run arrived `gapFrames` after the one before (as frames of time): the target covers the recent worst wait.
    /// The peak halves in about 5 s of runs every 20 ms.
    public mutating func noteArrival(gapFrames: Int) {
        gapPeakFrames = max(gapPeakFrames * 0.993, Double(min(gapFrames, maxTargetFrames)))
        updateTarget()
    }

    /// The jitter's share of the target: the worst recent wait plus one speaker buffer and a little margin.
    private var jitterFloor: Int { Int(gapPeakFrames) + pullFrames + 5 * sampleRate / 1000 }

    private mutating func updateTarget() {
        targetFrames = min(maxTargetFrames, max(minTargetFrames, jitterFloor + boostFrames))
    }

    /// Empties the buffer (sharing ended, sound turned off) and primes again.
    public mutating func reset() {
        readFrame = 0
        count = 0
        headMicros = nil
        playing = false
        calmFrames = 0
    }

    /// What `pull` did, for the latency measurement.
    public struct Pulled: Sendable, Equatable {
        /// The device's time of the first sample written (nil: silence).
        public var micros: UInt64?
        /// Frames of real sound written (the rest is silence).
        public var frames: Int
    }

    /// Writes `frames` frames of stereo output, one pointer per channel (the speaker's layout; `right` nil for mono),
    /// silence where nothing is due. Allocates nothing (it runs on the audio thread).
    public mutating func pull(frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>?) -> Pulled {
        left.update(repeating: 0, count: frames)
        right?.update(repeating: 0, count: frames)
        if !playing {
            guard count >= targetFrames, count > 0 else { return Pulled(micros: nil, frames: 0) }
            playing = true
            fadeLeft = Self.fadeFrames
        }
        pullFrames = max(pullFrames, frames)
        if count > targetFrames + slackFrames { drop(count - targetFrames) }
        let first = headMicros
        let n = min(frames, count)
        let cap = capacityFrames
        var read = readFrame
        for f in 0..<n {
            var g = gain
            if fadeLeft > 0 {
                g *= Float(Self.fadeFrames - fadeLeft + 1) / Float(Self.fadeFrames)
                fadeLeft -= 1
            }
            let o = read * channels
            left[f] = ring[o] * g
            right?[f] = ring[o + (channels > 1 ? 1 : 0)] * g
            read += 1
            if read == cap { read = 0 }
        }
        readFrame = read
        count -= n
        headMicros = count > 0 ? headMicros.map { $0 + duration(n) } : nil
        if n < frames {
            // Ran dry: prime again, with a little more room next time.
            playing = false
            underruns += 1
            calmFrames = 0
            boostFrames = max(0, min(maxTargetFrames, targetFrames + 10 * sampleRate / 1000) - jitterFloor)
            updateTarget()
        } else {
            calmFrames += n
            if calmFrames > 5 * sampleRate, boostFrames > 0 {
                boostFrames = max(0, boostFrames - 5 * sampleRate / 1000)
                calmFrames = 0
                updateTarget()
            }
        }
        return Pulled(micros: first, frames: n)
    }
}

/// Plays one device's sound live on the Mac's current default output (like iPhone Mirroring), with a small jitter
/// buffer (`JitterBuffer`) for low latency. It never changes the Mac's audio devices or volume: its own volume is a
/// gain on its own samples. The engine starts with the first sound and stops after a few quiet seconds (so the Mac's
/// output is not kept busy), and it is built again when the default output changes.
///
/// Thread-safe: `enqueue` from the network thread, the rest from anywhere.
public final class LiveAudioPlayer: @unchecked Sendable {
    /// Numbers for the window, the MCP tools and the log.
    public struct Stats: Sendable, Equatable {
        public var framesReceived = 0
        /// When the last sound arrived (Mac monotonic clock, µs); 0: never.
        public var lastArrivalMicros: UInt64 = 0
        public var sourceSampleRate = 0
        public var bufferedMilliseconds = 0.0
        public var targetMilliseconds = 0.0
        public var underruns = 0
        public var droppedMilliseconds = 0.0
        /// The output's own delay (device and stream latency), ms.
        public var outputLatencyMilliseconds = 0.0
        /// The last sample heard: its time on the device's clock and when it leaves the Mac's speaker (Mac clock), µs.
        public var lastPlayedDeviceMicros: UInt64 = 0
        public var lastPlayedMacMicros: UInt64 = 0
        /// Loudest sample in the last second, 0...1 (after volume).
        public var peak: Float = 0
        /// Loudest sample that arrived in the last second, 0...1 (as the device sent it, before volume).
        public var inputPeak: Float = 0
        /// Longest wait between two runs from the network in the last second, ms (network and device jitter).
        public var arrivalGapMilliseconds = 0.0
        public var engineRunning = false
        /// Sound onsets (a click after quiet): device time and Mac speaker time, µs; newest last. For latency tests.
        public var onsets: [Onset] = []
        public init() {}
    }

    public struct Onset: Sendable, Equatable {
        public var deviceMicros: UInt64
        public var macMicros: UInt64
    }

    private struct Shared {
        var buffer: JitterBuffer
        var stats = Stats()
        var quietFrames = 0
        var peakSince: UInt64 = 0
        var inputPeakSince: UInt64 = 0
    }

    public static let sampleRate = 48_000
    private let shared: OSAllocatedUnfairLock<Shared>
    private let queue: DispatchQueue
    private let resampler = AudioResampler(sampleRate: Double(LiveAudioPlayer.sampleRate), channels: 2)
    private let format = AVAudioFormat(standardFormatWithSampleRate: Double(LiveAudioPlayer.sampleRate), channels: 2)!
    // Engine state, only on `queue`.
    private var engine: AVAudioEngine?
    private var source: AVAudioSourceNode?
    private var configObserver: NSObjectProtocol?
    private var idleTimer: DispatchSourceTimer?
    private var outputLatencyMicros: UInt64 = 0
    private var enabled = true
    private let log: Logger
    /// After this long with no sound the engine stops.
    public var idleSeconds = 3.0

    public init(name: String = "device") {
        shared = OSAllocatedUnfairLock(initialState: Shared(buffer: JitterBuffer(sampleRate: Self.sampleRate, channels: 2)))
        queue = DispatchQueue(label: "MirrorHowl.liveAudio.\(name)", qos: .userInteractive)
        log = Logger(subsystem: "MirrorHowl", category: "sound")
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        idleTimer?.cancel()
        engine?.stop()
    }

    /// Volume of this device's sound, 0...1 (a gain on its samples; the Mac's volume is untouched).
    public var volume: Float {
        get { shared.withLock { $0.buffer.gain } }
        set { let v = max(0, min(1, newValue)); shared.withLock { $0.buffer.gain = v } }
    }

    /// Off: sound that still arrives is thrown away and the engine stops.
    public func setEnabled(_ on: Bool) {
        queue.async {
            self.enabled = on
            if !on { self.stopEngine(); self.shared.withLock { $0.buffer.reset() } }
        }
    }

    public var stats: Stats {
        shared.withLock { s in
            var out = s.stats
            out.bufferedMilliseconds = s.buffer.bufferedMilliseconds
            out.targetMilliseconds = s.buffer.targetMilliseconds
            out.underruns = s.buffer.underruns
            out.droppedMilliseconds = Double(s.buffer.droppedFrames) * 1000 / Double(Self.sampleRate)
            return out
        }
    }

    /// Clears what waits (the screen sharing ended or reconnected); keeps the engine for a moment.
    public func flush() {
        shared.withLock { $0.buffer.reset() }
    }

    /// A run of the device's sound from the network.
    public func enqueue(_ frame: AudioFrame) {
        let arrived = MonoClock.nowMicros()
        queue.async {
            guard self.enabled else { return }
            let samples = self.resampler.convert(s16le: frame.samples, sampleRate: frame.sampleRate, channels: frame.channels)
            guard !samples.isEmpty else { return }
            let loudest = samples.reduce(Float(0)) { max($0, abs($1)) }
            let first = self.shared.withLock { s in
                s.buffer.push(samples, micros: frame.ptsMicroseconds)
                let gap = s.stats.lastArrivalMicros > 0 ? Double(arrived &- s.stats.lastArrivalMicros) / 1000 : 0
                if gap > 0, gap < 1000 { s.buffer.noteArrival(gapFrames: Int(gap * Double(Self.sampleRate) / 1000)) }
                if arrived &- s.inputPeakSince > 1_000_000 {
                    s.stats.inputPeak = loudest; s.stats.arrivalGapMilliseconds = gap; s.inputPeakSince = arrived
                } else {
                    s.stats.inputPeak = max(s.stats.inputPeak, loudest); s.stats.arrivalGapMilliseconds = max(s.stats.arrivalGapMilliseconds, gap)
                }
                s.stats.framesReceived += 1
                s.stats.lastArrivalMicros = arrived
                defer { s.stats.sourceSampleRate = frame.sampleRate }
                return s.stats.sourceSampleRate != frame.sampleRate
            }
            if first {
                self.log.info("sound: \(frame.sampleRate) Hz, \(frame.channels) ch, runs of \(frame.frameCount) frames")
            }
            if self.engine == nil { self.startEngine() }
        }
    }

    // MARK: Engine (on `queue`)

    private func startEngine() {
        let engine = AVAudioEngine()
        let source = AVAudioSourceNode(format: format) { [weak self] isSilence, _, frameCount, list -> OSStatus in
            guard let self else { isSilence.pointee = true; return noErr }
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard buffers.count > 0, let left = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let right = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : nil
            self.render(Int(frameCount), left: left, right: right, isSilence: isSilence)
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            log.error("sound: the Mac's output could not start: \(error.localizedDescription, privacy: .public)")
            return
        }
        let output = engine.outputNode
        let latency = output.presentationLatency
        outputLatencyMicros = UInt64(max(0, latency) * 1_000_000)
        let outRate = output.outputFormat(forBus: 0).sampleRate
        self.engine = engine
        self.source = source
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            // The default output changed (headphones, AirPods, another speaker): build the engine again on the new one.
            self?.queue.async {
                guard let self, self.engine === engine else { return }
                self.log.info("sound: the Mac's output changed, starting again")
                self.stopEngine()
                if self.enabled { self.startEngine() }
            }
        }
        shared.withLock { s in
            s.stats.engineRunning = true
            s.stats.outputLatencyMilliseconds = Double(outputLatencyMicros) / 1000
            s.buffer.reset()
        }
        startIdleTimer()
        log.info("sound: playing on the Mac's output (\(Int(outRate)) Hz, output latency \(Int(latency * 1000)) ms)")
    }

    private func stopEngine() {
        idleTimer?.cancel()
        idleTimer = nil
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        guard let engine else { return }
        engine.stop()
        if let source { engine.detach(source) }
        self.engine = nil
        source = nil
        shared.withLock { $0.stats.engineRunning = false }
        log.info("sound: stopped")
    }

    private func startIdleTimer() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let last = self.shared.withLock { $0.stats.lastArrivalMicros }
            if MonoClock.nowMicros() &- last > UInt64(self.idleSeconds * 1_000_000) { self.stopEngine() }
        }
        idleTimer = t
        t.resume()
    }

    // MARK: Render (the audio thread)

    private func render(_ frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>?, isSilence: UnsafeMutablePointer<ObjCBool>) {
        // The audio thread renders about one buffer ahead of the speaker; the output adds its own latency.
        let now = MonoClock.nowMicros()
        let leaves = now + outputLatencyMicros + UInt64(frames) * 1_000_000 / UInt64(Self.sampleRate)
        shared.withLockUnchecked { s in // unchecked: the audio thread's pointers, used only inside
            let pulled = s.buffer.pull(frames: frames, left: left, right: right)
            if pulled.frames == 0 { isSilence.pointee = true }
            if let m = pulled.micros {
                s.stats.lastPlayedDeviceMicros = m
                s.stats.lastPlayedMacMicros = leaves
            }
            // Peak over the last second, and click onsets after 150 ms of quiet (latency tests).
            var peak: Float = 0
            var onsetAt = -1
            for i in 0..<pulled.frames {
                let v = abs(left[i])
                if v > peak { peak = v }
                if onsetAt < 0, v > 0.2, s.quietFrames >= Self.sampleRate * 15 / 100 { onsetAt = i }
                s.quietFrames = v < 0.02 ? s.quietFrames + 1 : 0
            }
            if pulled.frames < frames { s.quietFrames += frames - pulled.frames }
            if onsetAt >= 0, let m = pulled.micros {
                let offset = UInt64(onsetAt) * 1_000_000 / UInt64(Self.sampleRate)
                s.stats.onsets.append(Onset(deviceMicros: m + offset, macMicros: leaves + offset))
                if s.stats.onsets.count > 16 { s.stats.onsets.removeFirst() }
            }
            if now &- s.peakSince > 1_000_000 { s.stats.peak = peak; s.peakSince = now } else { s.stats.peak = max(s.stats.peak, peak) }
        }
    }
}
