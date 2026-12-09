import Foundation
import os
import MirrorKit

let hidLog = Logger(subsystem: "DeviceMirroring", category: "input")

/// Where the fast-touch helper lives (scripts/install-hid-helper.sh puts it there).
enum HIDHelperInstall {
    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Device Mirroring/hid", isDirectory: true)
    }
    static var python: URL { folder.appendingPathComponent("venv/bin/python3") }
    static var script: URL { folder.appendingPathComponent("devicemirroring-hid.py") }
    static var isInstalled: Bool {
        FileManager.default.isExecutableFile(atPath: python.path) && FileManager.default.fileExists(atPath: script.path)
    }

    /// The installer bundled in the app (same as scripts/install-hid-helper.sh in the repository).
    static var bundledInstaller: URL? { Bundle.main.url(forResource: "install-hid-helper", withExtension: "sh") }

    /// Runs the installer; returns the last lines of its output.
    static func install() async -> (ok: Bool, output: String) {
        guard let script = bundledInstaller else { return (false, "The installer is missing from the app. Run scripts/install-hid-helper.sh from the repository.") }
        return await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [script.path]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            p.terminationHandler = { proc in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(decoding: data, as: UTF8.self).split(separator: "\n").suffix(4).joined(separator: "\n")
                cont.resume(returning: (proc.terminationStatus == 0, text))
            }
            do { try p.run() } catch { cont.resume(returning: (false, "Could not run the installer.")) }
        }
    }
}

/// Finds a device's hardware UDID (what CoreDevice uses) with `xcrun devicectl list devices`.
/// Our protocol has its own device id; we match by model ("iPad16,3"), and by name when two have the same model.
enum DeviceDirectory {
    struct Entry: Sendable { var udid: String; var model: String; var name: String }

    static func list() async -> [Entry] {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("devicectl-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        let status: Int32 = await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            p.arguments = ["devicectl", "list", "devices", "--json-output", out.path, "--quiet"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.terminationHandler = { cont.resume(returning: $0.terminationStatus) }
            do { try p.run() } catch { cont.resume(returning: -1) }
        }
        guard status == 0, let data = try? Data(contentsOf: out), let json = try? JSONValue.decode(data) else { return [] }
        return (json["result"]?["devices"]?.arrayValue ?? []).compactMap { d in
            guard let udid = d["hardwareProperties"]?["udid"]?.stringValue else { return nil }
            return Entry(udid: udid, model: d["hardwareProperties"]?["productType"]?.stringValue ?? "",
                         name: d["deviceProperties"]?["name"]?.stringValue ?? "")
        }
    }

    static func udid(model: String, name: String) async -> String? {
        let matches = await list().filter { $0.model == model }
        if matches.count == 1 { return matches[0].udid }
        return matches.first { $0.name == name }?.udid ?? matches.first?.udid
    }
}

/// One `devicemirroring-hid` process for one device: newline-delimited JSON over stdin/stdout. Keeps the tunnel open,
/// restarts after a crash (with backoff), and reports "not ready" meanwhile so input falls back to the Agent Bridge.
final class HIDHelper: TouchInjector, @unchecked Sendable {
    let udid: String
    let deviceName: String
    var injectorName: String { "fast touch (CoreDevice)" }

    private let lock = NSLock()
    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var ready = false
    private var nextId = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    private var stopped = false
    private var restartNow = false
    /// Live touch lines are written in order on this queue (never on the caller's thread).
    private let writeQueue = DispatchQueue(label: "devicemirroring.hid.write", qos: .userInteractive)
    private var failures = 0
    private(set) var status = "Starting"
    /// Called on any thread when the status changes.
    var onStatus: (@Sendable (String, Bool) -> Void)?

    init(udid: String, deviceName: String) {
        self.udid = udid
        self.deviceName = deviceName
    }

    func isReady() async -> Bool { lock.withLock { ready } }

    func start() {
        lock.withLock { stopped = false }
        launch()
    }

    func stop() {
        let p = lock.withLock { () -> Process? in stopped = true; ready = false; return process }
        p?.terminate()
        failAll("Fast touch stopped.")
    }

    private func setStatus(_ s: String, ready r: Bool) {
        lock.withLock { status = s; ready = r }
        onStatus?(s, r)
    }

    private func launch() {
        guard HIDHelperInstall.isInstalled else { setStatus("Fast touch is not installed", ready: false); return }
        let p = Process()
        p.executableURL = HIDHelperInstall.python
        p.arguments = [HIDHelperInstall.script.path, "--udid", udid]
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            self?.received(data)
        }
        p.terminationHandler = { [weak self] _ in self?.exited() }
        do {
            try p.run()
            lock.withLock { process = p; input = inPipe.fileHandleForWriting; buffer = Data() }
            setStatus("Connecting to \(deviceName)", ready: false)
            hidLog.info("fast touch helper started for \(self.deviceName, privacy: .public)")
        } catch {
            setStatus("Fast touch could not start", ready: false)
        }
    }

    private func exited() {
        let (wasStopped, n, now) = lock.withLock { () -> (Bool, Int, Bool) in
            ready = false; process = nil; input = nil; failures += 1
            defer { restartNow = false }
            return (stopped, failures, restartNow)
        }
        failAll("The fast touch helper stopped.")
        guard !wasStopped else { return }
        if now { launch(); return }
        let delay = min(60.0, pow(2, Double(min(n, 6))))
        setStatus("Fast touch not available, retrying in \(Int(delay)) s", ready: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !self.lock.withLock({ self.stopped }) else { return }
            self.launch()
        }
    }

    private func received(_ data: Data) {
        var lines: [Data] = []
        lock.withLock {
            buffer.append(data)
            while let nl = buffer.firstIndex(of: 0x0A) {
                lines.append(buffer[buffer.startIndex..<nl])
                buffer = Data(buffer[(nl + 1)...])
            }
        }
        for line in lines {
            guard let msg = try? JSONValue.decode(line) else { continue }
            if let event = msg["event"]?.stringValue {
                if event == "reconnected" {
                    hidLog.info("fast touch for \(self.deviceName, privacy: .public) reconnected its tunnel in \(msg["ms"]?.intValue ?? -1) ms (\(msg["reason"]?.stringValue ?? "", privacy: .public))")
                    continue
                }
                if event == "ready" {
                    lock.withLock { failures = 0 }
                    let t = msg["tunnel_ms"]?.intValue ?? -1, s = msg["service_ms"]?.intValue ?? -1
                    hidLog.info("fast touch ready for \(self.deviceName, privacy: .public): tunnel \(t) ms, service \(s) ms")
                    setStatus("Fast touch ready", ready: true)
                } else {
                    hidLog.error("fast touch for \(self.deviceName, privacy: .public): \(msg["error"]?.stringValue ?? "", privacy: .public)")
                    setStatus("Fast touch can't reach \(deviceName). Check Developer Mode and pairing.", ready: false)
                }
                continue
            }
            guard let id = msg["id"]?.intValue else { continue }
            let cont = lock.withLock { pending.removeValue(forKey: id) }
            if msg["ok"]?.boolValue == true { cont?.resume(returning: msg) }
            else { cont?.resume(throwing: HubError("Fast touch failed: \(msg["error"]?.stringValue ?? "unknown")")) }
        }
    }

    private func failAll(_ message: String) {
        let all = lock.withLock { () -> [CheckedContinuation<JSONValue, Error>] in let a = Array(pending.values); pending.removeAll(); return a }
        for c in all { c.resume(throwing: HubError(message)) }
    }

    /// Sends one request and waits for its reply (or a timeout).
    @discardableResult
    func request(_ body: [String: JSONValue], timeout: Duration = .seconds(5)) async throws -> JSONValue {
        let started = Date()
        let reply: JSONValue = try await withCheckedThrowingContinuation { cont in
            let (id, handle) = lock.withLock { () -> (Int, FileHandle?) in
                let id = nextId; nextId += 1
                if input != nil { pending[id] = cont }
                return (id, input)
            }
            guard let handle else { cont.resume(throwing: HubError("Fast touch is not running.")); return }
            var b = body
            b["id"] = .int(id)
            var line = JSONValue.object(b).encoded()
            line.append(0x0A)
            do { try handle.write(contentsOf: line) } catch {
                lock.withLock { pending.removeValue(forKey: id) }?.resume(throwing: HubError("Fast touch is not running."))
                return
            }
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.lock.withLock { self?.pending.removeValue(forKey: id) }?.resume(throwing: HubError("Fast touch did not answer."))
            }
        }
        let op = body["op"]?.stringValue ?? "?"
        hidLog.info("input \(op, privacy: .public) via coredevice in \(Int(Date().timeIntervalSince(started) * 1000)) ms (helper \(reply["ms"]?.doubleValue ?? -1, format: .fixed(precision: 1)) ms)")
        return reply
    }

    /// One live touch event, fire and forget: no reply, in order, never blocks the caller.
    func stream(_ body: [String: JSONValue]) {
        guard let handle = lock.withLock({ ready ? input : nil }) else { return }
        let line = JSONValue.object(body).encoded() + Data([0x0A])
        writeQueue.async { try? handle.write(contentsOf: line) }
    }

    /// A real round trip to the device. Not answered in 1 s: the helper itself is stuck, start it again at once.
    /// "stale": the helper found the tunnel half dead and is reconnecting it.
    func checkAlive() async {
        guard lock.withLock({ ready }) else { return }
        do {
            try await request(["op": "ping"], timeout: .seconds(1))
        } catch {
            let message = error.localizedDescription
            if message.contains("stale") {
                hidLog.info("fast touch for \(self.deviceName, privacy: .public): tunnel went stale, helper reconnecting")
            } else {
                hidLog.error("fast touch for \(self.deviceName, privacy: .public) did not answer a ping in 1 s; restarting the helper")
                restart()
            }
        }
    }

    /// Ends the helper and starts it again at once (not with the crash backoff).
    func restart() {
        let p = lock.withLock { () -> Process? in restartNow = true; return process }
        setStatus("Reconnecting fast touch", ready: false)
        p?.terminate()
    }

    // TouchInjector

    func tap(nx: Double, ny: Double, hold: Double) async throws {
        try await request(["op": "tap", "x": .double(nx), "y": .double(ny), "hold": .double(hold)], timeout: .seconds(hold + 1))
    }

    func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws {
        let total = (points.last?.ms ?? 0) / 1000
        try await request(["op": "path", "edge": .int(edge.rawValue),
                           "points": .array(points.map { [.double($0.x), .double($0.y), .double($0.ms)] })],
                          timeout: .seconds(total + 1))
    }

    func button(_ name: HIDButton, hold: Double) async throws {
        try await request(["op": "button", "page": .int(name.usage.page), "code": .int(name.usage.code), "hold": .double(hold)], timeout: .seconds(hold + 1))
    }
}
