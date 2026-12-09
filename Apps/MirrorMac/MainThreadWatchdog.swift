#if DEBUG
import Foundation
import os

/// Debug builds: logs when the main thread stops answering for more than 250 ms (Console, DeviceMirroring, watchdog).
/// The main thread beats every 50 ms; a background timer checks the beat. Thread.callStackSymbols can only read the
/// calling thread's stack, so the log names the stall and its length; for the main thread's stack use the hang report
/// macOS writes, or `sample "Device Mirroring"` while it happens.
final class MainThreadWatchdog: @unchecked Sendable {
    static let shared = MainThreadWatchdog()
    private let log = Logger(subsystem: "DeviceMirroring", category: "watchdog")
    private let lock = NSLock()
    private var lastBeat = Date()
    private var reported = false
    private var timer: DispatchSourceTimer?
    private var beat: Timer?

    func start() {
        guard timer == nil else { return }
        beat = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.mainBeat() }
        RunLoop.main.add(beat!, forMode: .common)
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "devicemirroring.watchdog", qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: 0.05)
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        timer = t
    }

    private func mainBeat() {
        let now = Date()
        let (gap, was) = lock.withLock { () -> (TimeInterval, Bool) in
            defer { lastBeat = now; reported = false }
            return (now.timeIntervalSince(lastBeat), reported)
        }
        if was || gap > 0.25 { log.error("main thread was blocked for \(Int(gap * 1000)) ms") }
    }

    private func check() {
        let gap = lock.withLock { () -> TimeInterval? in
            let g = Date().timeIntervalSince(lastBeat)
            guard g > 0.25, !reported else { return nil }
            reported = true
            return g
        }
        if let gap {
            log.error("main thread blocked for more than \(Int(gap * 1000)) ms (still blocked)")
            FileHandle.standardError.write(Data("[watchdog] main thread blocked > \(Int(gap * 1000)) ms\n".utf8))
        }
    }
}
#endif
