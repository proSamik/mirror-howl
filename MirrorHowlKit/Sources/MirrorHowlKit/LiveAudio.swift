import AVFAudio
import AudioToolbox
#if os(macOS)
import CoreAudio
#endif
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
                maxMilliseconds: Int = 160, slackMilliseconds: Int = 40, capacityMilliseconds: Int = 1000,
                headroomMilliseconds: Int = 120, lateGraceMilliseconds: Int = 1000, floorBlockMilliseconds: Int = 5000) {
        self.sampleRate = sampleRate
        self.channels = channels
        let f = { (ms: Int) in ms * sampleRate / 1000 }
        targetFrames = f(targetMilliseconds)
        minTargetFrames = f(minMilliseconds)
        maxTargetFrames = f(maxMilliseconds)
        slackFrames = f(slackMilliseconds)
        latencyHeadroomFrames = f(headroomMilliseconds)
        lateGraceFrames = f(lateGraceMilliseconds)
        floorBlockFrames = f(floorBlockMilliseconds)
        ring = [Float](repeating: 0, count: max(f(capacityMilliseconds), f(maxMilliseconds) * 2) * channels)
    }

    public var bufferedMilliseconds: Double { Double(count) * 1000 / Double(sampleRate) }
    public var targetMilliseconds: Double { Double(targetFrames) * 1000 / Double(sampleRate) }

    private func duration(_ frames: Int) -> UInt64 { UInt64(frames) * 1_000_000 / UInt64(sampleRate) }

    /// Most delay allowed on top of the sender's own (the lowest recent age): the target plus `latencyHeadroomFrames`.
    public var maxLatencyFrames: Int { targetFrames + latencyHeadroomFrames }
    public var latencyHeadroomFrames: Int
    /// Runs dropped because they arrived too late to play in time.
    public private(set) var lateFrames = 0
    /// The lowest age of recent runs, frames: what capture, the device and the network take at best. Sound older than
    /// this plus the headroom waited somewhere (a stall, a queue) and is dropped.
    public var ageFloorFrames: Int? { floorBlocks.isEmpty ? nil : floorBlocks.min() }
    /// Lowest age per block of `floorBlockFrames` of sound, the last two blocks: the floor follows a lasting rise
    /// within two blocks and a fall at once.
    private var floorBlocks: [Int] = []
    private var floorBlockFill = 0
    private let floorBlockFrames: Int
    /// Frames of late runs in a row; after `lateGraceFrames` the higher age is taken as the new floor (the device's
    /// own delay rose, e.g. after another app took the audio), so sound plays instead of staying silent.
    private var lateStreakFrames = 0
    public var lateGraceFrames: Int

    /// Adds a run of interleaved samples whose first sample was captured at `micros` (the device's clock).
    ///
    /// `ageMicros`, when the clocks are known: how old the run already is (Mac now minus its capture time on the Mac's
    /// clock). Its delay when it plays is its age plus what waits before it. Above the floor (`ageFloorFrames`) that
    /// is kept under `maxLatencyFrames`: the oldest waiting sound is dropped to make room, and a run that is itself
    /// too old (a burst after a stall, sound that waited in a queue) is dropped. Drop rather than drift.
    public mutating func push(_ samples: UnsafeBufferPointer<Float>, micros: UInt64, ageMicros: Int64? = nil) {
        var frames = samples.count / channels
        guard frames > 0 else { return }
        if let ageMicros {
            let age = Int(max(0, ageMicros) * Int64(sampleRate) / 1_000_000)
            var excess = age - (ageFloorFrames ?? age)
            if excess > latencyHeadroomFrames {
                if lateStreakFrames < lateGraceFrames {
                    lateStreakFrames += frames
                    lateFrames += frames
                    return
                }
                floorBlocks = [age] // a lasting rise: the new normal
                floorBlockFill = 0
                excess = 0
            }
            lateStreakFrames = 0
            noteFloor(age, frames: frames)
            let room = maxLatencyFrames - max(0, excess)
            if count > room { drop(count - room) }
        }
        var src = 0
        if frames > capacityFrames { // longer than the whole ring: keep the newest part
            src = (frames - capacityFrames) * channels
            frames = capacityFrames
        }
        let free = capacityFrames - count
        if frames > free { drop(frames - free) }
        // The newest run sets the time: what waits is taken to be just before it (sound the device or the network
        // left out is not counted as delay that is not there).
        let first = micros + duration(src / channels)
        headMicros = first >= duration(count) ? first - duration(count) : 0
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

    public mutating func push(_ samples: [Float], micros: UInt64, ageMicros: Int64? = nil) {
        samples.withUnsafeBufferPointer { push($0, micros: micros, ageMicros: ageMicros) }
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

    private mutating func noteFloor(_ age: Int, frames: Int) {
        if floorBlocks.isEmpty { floorBlocks = [age] }
        floorBlocks[floorBlocks.count - 1] = min(floorBlocks[floorBlocks.count - 1], age)
        floorBlockFill += frames
        if floorBlockFill >= floorBlockFrames {
            floorBlockFill = 0
            floorBlocks.append(age)
            if floorBlocks.count > 2 { floorBlocks.removeFirst() }
        }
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
        floorBlocks = []
        floorBlockFill = 0
        lateStreakFrames = 0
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
        /// Sound stops (quiet after sound, e.g. a pause): Mac speaker time of the first quiet sample, µs; newest last.
        public var stops: [UInt64] = []
        /// How old the runs were when they arrived (Mac arrival minus the device's capture time, through the clock
        /// sync), lowest and highest in the last second, ms. Nil before the clock is known.
        public var arrivalAgeMin: Double?
        public var arrivalAgeMax: Double?
        /// The lowest recent age (the device's and network's own delay, which the Mac cannot shorten), ms.
        public var ageFloorMilliseconds: Double?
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
        var loudFrames = 0
        /// device − Mac clock, µs (DeviceSound sets it from the clock sync).
        var clockOffset: Int64?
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
            out.droppedMilliseconds = Double(s.buffer.droppedFrames + s.buffer.lateFrames) * 1000 / Double(Self.sampleRate)
            out.ageFloorMilliseconds = s.buffer.ageFloorFrames.map { Double($0) * 1000 / Double(Self.sampleRate) }
            return out
        }
    }

    /// The device's clock against the Mac's (device − Mac, µs), from the clock sync, for the arrival ages.
    public func setClockOffset(_ offset: Int64?) { shared.withLock { $0.clockOffset = offset } }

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
                let ageMicros = s.clockOffset.map { Int64(arrived) - (Int64(frame.ptsMicroseconds) - $0) }
                s.buffer.push(samples, micros: frame.ptsMicroseconds, ageMicros: ageMicros)
                let gap = s.stats.lastArrivalMicros > 0 ? Double(arrived &- s.stats.lastArrivalMicros) / 1000 : 0
                let age = s.clockOffset.map { Double(Int64(arrived) - (Int64(frame.ptsMicroseconds) - $0)) / 1000 }
                if gap > 0, gap < 1000 { s.buffer.noteArrival(gapFrames: Int(gap * Double(Self.sampleRate) / 1000)) }
                if arrived &- s.inputPeakSince > 1_000_000 {
                    s.stats.inputPeak = loudest; s.stats.arrivalGapMilliseconds = gap; s.inputPeakSince = arrived
                    s.stats.arrivalAgeMin = age; s.stats.arrivalAgeMax = age
                } else {
                    s.stats.inputPeak = max(s.stats.inputPeak, loudest); s.stats.arrivalGapMilliseconds = max(s.stats.arrivalGapMilliseconds, gap)
                    if let age {
                        s.stats.arrivalAgeMin = min(s.stats.arrivalAgeMin ?? age, age)
                        s.stats.arrivalAgeMax = max(s.stats.arrivalAgeMax ?? age, age)
                    }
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
        // What the output adds after the engine (device and stream latency, safety offset, its buffer), read from
        // Core Audio; AVAudioEngine's own figure leaves most of it out. Reading changes nothing.
        let latency = max(output.presentationLatency, Self.deviceOutputLatency(output) ?? 0)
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

    /// Seconds from the output unit's input to the speaker on its Core Audio device, nil when it cannot be read.
    private static func deviceOutputLatency(_ output: AVAudioOutputNode) -> Double? {
        #if os(macOS)
        guard let unit = output.audioUnit else { return nil }
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, &size) == noErr,
              device != 0 else { return nil }
        func value(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput,
                   object: AudioObjectID? = nil) -> UInt32 {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            var v: UInt32 = 0
            var s = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(object ?? device, &address, 0, nil, &s, &v) == noErr ? v : 0
        }
        var rate = Float64(0)
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        var rateAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &rateAddress, 0, nil, &rateSize, &rate) == noErr, rate > 0 else { return nil }
        var frames = value(kAudioDevicePropertyLatency) + value(kAudioDevicePropertySafetyOffset)
            + value(kAudioDevicePropertyBufferFrameSize, scope: kAudioObjectPropertyScopeGlobal)
        // The first output stream's own latency.
        var streamsAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeOutput,
                                                        mElement: kAudioObjectPropertyElementMain)
        var streamsSize = UInt32(0)
        if AudioObjectGetPropertyDataSize(device, &streamsAddress, 0, nil, &streamsSize) == noErr, streamsSize >= UInt32(MemoryLayout<AudioStreamID>.size) {
            var stream = AudioStreamID(0)
            var one = UInt32(MemoryLayout<AudioStreamID>.size)
            if AudioObjectGetPropertyData(device, &streamsAddress, 0, nil, &one, &stream) == noErr, stream != 0 {
                frames += value(kAudioStreamPropertyLatency, scope: kAudioObjectPropertyScopeGlobal, object: stream)
            }
        }
        return Double(frames) / rate
        #else
        return nil
        #endif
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
        // The audio thread renders about one device buffer ahead of the speaker; `outputLatencyMicros` counts that
        // buffer and the device's own latency.
        let now = MonoClock.nowMicros()
        let leaves = now + outputLatencyMicros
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
            var stopAt = Int.min
            let quietRun = Self.sampleRate * 15 / 100
            for i in 0..<frames {
                let v = i < pulled.frames ? abs(left[i]) : 0
                if v > peak { peak = v }
                if onsetAt < 0, v > 0.02, s.quietFrames >= quietRun { onsetAt = i }
                if v < 0.004 {
                    s.quietFrames += 1
                    // 20 ms of quiet after 150 ms of sound: the sound stopped where the quiet began.
                    if s.quietFrames == Self.sampleRate / 50, s.loudFrames >= quietRun { stopAt = i - Self.sampleRate / 50 }
                    if s.quietFrames >= Self.sampleRate / 50 { s.loudFrames = 0 }
                } else {
                    s.quietFrames = 0
                    s.loudFrames += 1
                }
            }
            if stopAt != Int.min { // may be before this buffer (the quiet began in the last one)
                let at = Int64(leaves) + Int64(stopAt) * 1_000_000 / Int64(Self.sampleRate)
                s.stats.stops.append(UInt64(max(0, at)))
                if s.stats.stops.count > 16 { s.stats.stops.removeFirst() }
            }
            if onsetAt >= 0, let m = pulled.micros {
                let offset = UInt64(onsetAt) * 1_000_000 / UInt64(Self.sampleRate)
                s.stats.onsets.append(Onset(deviceMicros: m + offset, macMicros: leaves + offset))
                if s.stats.onsets.count > 16 { s.stats.onsets.removeFirst() }
            }
            if now &- s.peakSince > 1_000_000 { s.stats.peak = peak; s.peakSince = now } else { s.stats.peak = max(s.stats.peak, peak) }
        }
    }
}
