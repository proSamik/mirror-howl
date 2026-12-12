import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Live device sound")
struct LiveAudioTests {
    /// 10 ms of stereo at 48 kHz, every sample `value`.
    private func run(_ value: Float, ms: Int = 10) -> [Float] { [Float](repeating: value, count: ms * 48 * 2) }

    private func pull(_ b: inout JitterBuffer, frames: Int) -> (JitterBuffer.Pulled, [Float], [Float]) {
        var l = [Float](repeating: 9, count: frames), r = [Float](repeating: 9, count: frames)
        let p = l.withUnsafeMutableBufferPointer { lp in
            r.withUnsafeMutableBufferPointer { rp in b.pull(frames: frames, left: lp.baseAddress!, right: rp.baseAddress!) }
        }
        return (p, l, r)
    }

    @Test func primesThenPlaysWithTheDeviceTime() {
        var b = JitterBuffer(targetMilliseconds: 40, minMilliseconds: 40)
        b.push(run(0.5, ms: 20), micros: 1_000_000)
        // Not enough yet: silence, nothing taken.
        let (early, l0, _) = pull(&b, frames: 480)
        #expect(early.frames == 0 && early.micros == nil && l0.allSatisfy { $0 == 0 })
        #expect(b.count == 960)
        b.push(run(0.5, ms: 20), micros: 1_020_000)
        let (p, l, r) = pull(&b, frames: 480)
        #expect(p.frames == 480 && p.micros == 1_000_000)
        #expect(l.last == 0.5 && r.last == 0.5)
        #expect(l.first! < 0.5) // short fade-in, no click
        // The next pull starts 10 ms later on the device's clock.
        #expect(pull(&b, frames: 480).0.micros == 1_010_000)
    }

    @Test func dropsRatherThanDrifts() {
        var b = JitterBuffer(targetMilliseconds: 50, minMilliseconds: 40, slackMilliseconds: 60)
        // A burst of 300 ms (sound held up by the network): playing keeps only the newest 50 ms.
        for i in 0..<30 { b.push(run(0.1), micros: UInt64(i) * 10_000) }
        let (p, _, _) = pull(&b, frames: 480)
        #expect(p.micros == 250_000) // the oldest 250 ms were dropped
        #expect(b.droppedFrames == 250 * 48)
        #expect(abs(b.bufferedMilliseconds - 40) < 0.01)
    }

    @Test func underrunPrimesAgainWithMoreRoom() {
        var b = JitterBuffer(targetMilliseconds: 40, minMilliseconds: 40, maxMilliseconds: 60)
        b.push(run(0.3, ms: 40), micros: 0)
        #expect(pull(&b, frames: 1440).0.frames == 1440)
        let (p, l, _) = pull(&b, frames: 960) // only 10 ms left
        #expect(p.frames == 480 && l[479] != 0 && l[480] == 0)
        #expect(b.underruns == 1 && !b.playing)
        #expect(b.targetMilliseconds == 50)
        b.push(run(0.3, ms: 40), micros: 100_000)
        #expect(pull(&b, frames: 480).0.frames == 0) // 40 ms < the new 50 ms target
        // Raised at most to the maximum.
        for _ in 0..<5 {
            b.push(run(0.3, ms: 60), micros: 0)
            _ = pull(&b, frames: 48_000)
        }
        #expect(b.targetMilliseconds == 60)
    }

    @Test func targetFollowsTheJitter() {
        var b = JitterBuffer(targetMilliseconds: 50, minMilliseconds: 30, maxMilliseconds: 160)
        b.push(run(0.1, ms: 60), micros: 0)
        _ = pull(&b, frames: 512) // the speaker pulls 512 frames at a time
        // Runs every 20 ms with one 45 ms wait: the target covers it and one pull, and no more.
        b.noteArrival(gapFrames: 960)
        b.noteArrival(gapFrames: 45 * 48)
        #expect(abs(b.targetMilliseconds - (45 + 512.0 / 48 + 5)) < 0.1)
        // Calm runs: the peak is slowly forgotten, never below the minimum.
        for _ in 0..<2000 { b.noteArrival(gapFrames: 960) }
        #expect(abs(b.targetMilliseconds - (20 + 512.0 / 48 + 5)) < 0.5)
        // A huge stall does not push the target past the maximum.
        b.noteArrival(gapFrames: 48_000)
        #expect(b.targetMilliseconds == 160)
    }

    /// Three minutes of simulated sound: runs of 20 ms with network jitter, a 1.5 s stall at one minute whose sound
    /// then arrives in one burst, and the device's clock 300 ppm slow, exact or fast against the Mac's. The delay from
    /// capture to leaving the buffer stays bounded the whole time (it used to grow to seconds).
    @Test(arguments: [-300e-6, 0, 300e-6])
    func latencyStaysBoundedWithBurstsStallsAndDrift(drift: Double) {
        var b = JitterBuffer()
        let offset: Int64 = 7_000_000 // device clock minus Mac clock
        let run = [Float](repeating: 0.1, count: 960 * 2)
        var produced = 0.0 // Mac time of the next capture, µs
        var queue: [(arrive: Int64, capture: Int64)] = []
        var seed: UInt64 = 42
        func jitter() -> Int64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int64(seed >> 33) % 25_000 }
        var worst = 0.0, sum = 0.0, n = 0.0
        var lastBurstLatency = 0.0, overTarget = 0.0
        var l = [Float](repeating: 0, count: 480), r = l
        for step in 0..<18_000 { // 10 ms each: three minutes
            let now = Int64(step) * 10_000
            while produced <= Double(now) {
                let capture = Int64(produced)
                var arrive = capture + 20_000 + jitter()
                let inMinute = capture % 120_000_000
                if inMinute >= 60_000_000, inMinute < 61_500_000 { arrive = capture - inMinute + 61_520_000 } // stall, then burst
                queue.append((arrive, capture))
                produced += 20_000 / (1 + drift) // a fast device clock makes 20 ms of its time sooner
            }
            while let first = queue.first, first.arrive <= now {
                queue.removeFirst()
                b.push(run, micros: UInt64(first.capture + offset), ageMicros: now - first.capture)
            }
            let p = l.withUnsafeMutableBufferPointer { lp in
                r.withUnsafeMutableBufferPointer { rp in b.pull(frames: 480, left: lp.baseAddress!, right: rp.baseAddress!) }
            }
            guard step > 500, let m = p.micros else { continue }
            let latency = Double(now - (Int64(m) - offset)) / 1000
            worst = max(worst, latency)
            sum += latency; n += 1
            let inMinute = now % 120_000_000
            if inMinute >= 61_500_000, inMinute < 62_000_000 { lastBurstLatency = max(lastBurstLatency, latency) }
            overTarget = max(overTarget, b.bufferedMilliseconds - b.targetMilliseconds)
        }
        #expect(overTarget <= 40 + 21) // never more than the slack and one run over the target
        #expect(worst < 300, "worst \(worst) ms")
        #expect(sum / n < 120, "mean \(sum / n) ms")
        #expect(lastBurstLatency < 300) // right after a stall the old sound is dropped, not played late
        #expect(b.lateFrames > 0) // the stalled runs were too old to play
    }

    @Test func aLastingRiseOfTheDevicesDelayIsFollowed() {
        // Every run 2 s old from the start (the device's own delay): it plays, nothing is dropped as late.
        var b = JitterBuffer(targetMilliseconds: 40, minMilliseconds: 40, lateGraceMilliseconds: 200)
        for i in 0..<10 { b.push(run(0.2, ms: 10), micros: UInt64(i) * 10_000, ageMicros: 2_000_000) }
        #expect(b.lateFrames == 0 && b.count == 4800 && b.ageFloorFrames == 96_000)
        // The delay jumps by half a second and stays (iPadOS after another app took the audio): 200 ms of sound is
        // dropped, then the new delay is the floor and sound plays again.
        for i in 0..<30 { b.push(run(0.2, ms: 10), micros: 100_000 + UInt64(i) * 10_000, ageMicros: 2_500_000) }
        #expect(b.lateFrames == 20 * 480 && b.ageFloorFrames == 120_000 && b.count > 0)
        // One run on time again lowers the floor at once and trims what waits to fit.
        b.push(run(0.2, ms: 10), micros: 500_000, ageMicros: 2_000_000)
        #expect(b.ageFloorFrames == 96_000 && b.count <= b.maxLatencyFrames + 480)
    }

    @Test func volumeAndMonoAndOverflow() {
        var b = JitterBuffer(targetMilliseconds: 10, minMilliseconds: 10, capacityMilliseconds: 100)
        b.gain = 0.5
        b.push(run(0.8, ms: 30), micros: 0)
        var l = [Float](repeating: 1, count: 960)
        let p = l.withUnsafeMutableBufferPointer { b.pull(frames: 960, left: $0.baseAddress!, right: nil) }
        #expect(p.frames > 0 && abs(l[400] - 0.4) < 0.0001)
        // More than the ring holds: the newest part stays, nothing crashes.
        var small = JitterBuffer(targetMilliseconds: 10, minMilliseconds: 10, maxMilliseconds: 20, capacityMilliseconds: 40)
        small.push(run(0.2, ms: 100), micros: 0)
        #expect(small.count == small.capacityFrames && small.headMicros == 60_000)
        small.reset()
        #expect(small.count == 0 && small.headMicros == nil && !small.playing)
    }

    @Test func playerTakesFramesOfAnyRate() async throws {
        let player = LiveAudioPlayer(name: "test")
        player.setEnabled(false) // no engine in tests: frames are thrown away while off
        player.enqueue(AudioFrame(ptsMicroseconds: 0, sampleRate: 44_100, channels: 2, samples: Data(count: 441 * 4)))
        try await Task.sleep(for: .milliseconds(50))
        #expect(player.stats.framesReceived == 0)
        player.volume = 2
        #expect(player.volume == 1)
    }

    @Test func setDeviceSoundTool() async throws {
        let box = AgentToolbox(hub: SoundHub(), settleDelay: .zero)
        #expect(box.tools.contains { $0.name == "set_device_sound" })
        let r = await box.call("set_device_sound", arguments: ["on": false, "volume": 0.5])
        guard case .text(let t) = r.content.first else { Issue.record("text"); return }
        #expect(t.contains("\"on\" : false") && t.contains("0.5"))
        let bad = await box.call("set_device_sound", arguments: ["volume": 3])
        #expect(bad.isError)
        let none = await box.call("set_device_sound", arguments: [:])
        #expect(none.isError)
        let info = await box.call("get_device_info", arguments: [:])
        guard case .text(let i) = info.content.first else { Issue.record("text"); return }
        #expect(i.contains("\"live\" : true"))
    }
}

private struct SoundHub: DeviceHub {
    func listDevices() async -> [DeviceSummary] {
        var d = DeviceSummary(id: "D1", name: "iPad", model: "iPad", systemVersion: "27.0", screenStreaming: true, cameraStreaming: false,
                              screenWidthPoints: 1, screenHeightPoints: 1, screenWidthPixels: 1, screenHeightPixels: 1, orientation: "up", controlReady: true)
        d.sound = DeviceSoundInfo(on: true, volume: 1, live: true, state: "Playing on the Mac", latencyMs: 90)
        return [d]
    }
    func screenshot(deviceId: String?, maxWidth: Int?) async throws -> Screenshot { throw HubError.noScreenFrame }
    func cameraFrame(deviceId: String?, maxWidth: Int?) async throws -> Data { throw HubError.noCameraFrame }
    func control(deviceId: String?) async throws -> DeviceControl { throw HubError.noDevice }
    func startScreenShare(deviceId: String?) async throws -> String { "" }
    func stopScreenShare(deviceId: String?) async throws -> String { "" }
    func setCamera(deviceId: String?, on: Bool, position: CameraPosition?) async throws -> String { "" }
    func sendFile(deviceId: String?, path: String?, name: String?, data: Data?) async throws -> String { "" }
    func receivedFiles() async -> [ReceivedFileInfo] { [] }
    func cameraCapabilities(deviceId: String?) async throws -> CameraCapabilities { throw HubError.noDevice }
    func setCameraSettings(deviceId: String?, settings: CameraSettings) async throws -> CameraCapabilities { throw HubError.noDevice }
    func setDeviceSound(deviceId: String?, on: Bool?, volume: Double?) async throws -> DeviceSoundInfo {
        DeviceSoundInfo(on: on ?? true, volume: volume ?? 1, live: false, state: "Off")
    }
}
