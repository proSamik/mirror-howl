import Foundation

/// Mixes timed runs of samples from several sources (the device's sound, the Mac's microphone) into one contiguous
/// track for a recording. Pure logic, no audio APIs: samples are Float, interleaved, at one rate and channel count.
///
/// Each source adds runs stamped with their time on the recording's clock (µs). A run lands at the sample position its
/// time gives, except that a run within `snapMicros` of where the source's previous run ended continues it exactly, so
/// clock jitter does not open clicks or tiny gaps. Sources add into one buffer (a sum, clamped when taken out). `take`
/// hands out everything older than `now - holdBackMicros`, filling silence where no source had anything (a reconnect
/// gap, for example), so the output never has holes and its time is always `startMicros + position / rate`.
public struct AudioMixer: Sendable {
    public let sampleRate: Int
    public let channels: Int
    /// Time of output position 0.
    public let startMicros: UInt64
    /// How far behind `now` output is held back, so late runs (network jitter) are still mixed in.
    public var holdBackMicros: UInt64
    /// A run this close to where its source left off continues it.
    public var snapMicros: UInt64
    /// Runs further ahead than this (a clock jump) are dropped, so memory stays bounded.
    public var maxAheadMicros: UInt64 = 10_000_000

    /// Sample frames handed out so far (the position of `pending[0]`).
    public private(set) var emittedFrames: Int64 = 0
    /// Interleaved samples from `emittedFrames` on, summed over the sources.
    private var pending: [Float] = []
    /// Per source: the frame position just after its last run.
    private var nextFrame: [Int: Int64] = [:]
    /// Samples dropped because they arrived after their time was handed out.
    public private(set) var lateFrames = 0

    public init(sampleRate: Int = 48_000, channels: Int = 2, startMicros: UInt64, holdBackMicros: UInt64 = 300_000,
                snapMicros: UInt64 = 40_000) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.startMicros = startMicros
        self.holdBackMicros = holdBackMicros
        self.snapMicros = snapMicros
    }

    /// Frame position of a time on the recording's clock (negative before the start).
    public func position(of micros: UInt64) -> Int64 {
        let delta = Int64(bitPattern: micros &- startMicros) // signed difference
        return delta * Int64(sampleRate) / 1_000_000
    }

    /// Time of a frame position.
    public func time(of frame: Int64) -> UInt64 {
        UInt64(Int64(bitPattern: startMicros) + frame * 1_000_000 / Int64(sampleRate))
    }

    /// Adds a run of interleaved samples from `source`, starting at `micros`.
    public mutating func add(source: Int, micros: UInt64, samples: [Float]) {
        let frames = samples.count / channels
        guard frames > 0 else { return }
        var at = position(of: micros)
        if let expected = nextFrame[source], abs(at - expected) <= Int64(snapMicros) * Int64(sampleRate) / 1_000_000 {
            at = expected
        }
        nextFrame[source] = at + Int64(frames)
        guard at - emittedFrames <= Int64(maxAheadMicros) * Int64(sampleRate) / 1_000_000 else { return }
        var skip = 0
        if at < emittedFrames { // partly or wholly too late
            skip = Int(min(Int64(frames), emittedFrames - at))
            lateFrames += skip
            if skip == frames { return }
        }
        let first = Int(at - emittedFrames) + skip // frame index in `pending`
        let needed = (first + frames - skip) * channels
        if pending.count < needed { pending.append(contentsOf: repeatElement(0, count: needed - pending.count)) }
        samples.withUnsafeBufferPointer { src in
            pending.withUnsafeMutableBufferPointer { dst in
                var d = first * channels
                for i in (skip * channels)..<(frames * channels) {
                    dst[d] += src[i]
                    d += 1
                }
            }
        }
    }

    /// Hands out the mix up to `now - holdBackMicros` (or up to `now` when `flush`), silence where nothing arrived.
    /// Returns the time of the first sample and the interleaved samples; empty when nothing is due.
    public mutating func take(now: UInt64, flush: Bool = false) -> (micros: UInt64, samples: [Float]) {
        let until = position(of: flush ? now : (now >= holdBackMicros ? now - holdBackMicros : 0))
        guard until > emittedFrames else { return (time(of: emittedFrames), []) }
        let frames = Int(until - emittedFrames)
        let count = frames * channels
        if pending.count < count { pending.append(contentsOf: repeatElement(0, count: count - pending.count)) }
        var out = Array(pending[0..<count])
        for i in out.indices { out[i] = max(-1, min(1, out[i])) }
        pending.removeFirst(count)
        let at = time(of: emittedFrames)
        emittedFrames += Int64(frames)
        return (at, out)
    }
}
