import Foundation
import os
import MirrorHowlKit

let hidLog = Logger(subsystem: "MirrorHowl", category: "input")

/// Finds a device's hardware UDID (what CoreDevice uses) with `xcrun devicectl list devices`.
/// Our protocol has its own device id; we match by model ("iPad16,3"), and by exact name when two have the same model
/// (CoreDeviceMatch). No unique match: nil, and fast touch stays off rather than drive another device.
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

    static func match(model: String, name: String) async -> CoreDeviceMatch.Outcome {
        let all = await list().map { CoreDeviceMatch.Candidate(udid: $0.udid, model: $0.model, name: $0.name) }
        return CoreDeviceMatch.match(model: model, name: name, in: all)
    }
}


/// Where a device's other CoreDevice services listen: the tunnel's address and each service's port (from RSD).
struct CoreDeviceEndpoint: Sendable {
    let address: String
    let ports: [String: Int]
}

/// The open path to one device's HID service: the tunnel assertion, the RSD connection that listed the services,
/// the Indigo HID service that takes touches, buttons and keys, and the universal HID service, used only to ping.
private final class HIDLink: Sendable {
    let id: Int
    let tunnel: CoreDeviceTunnel
    let rsd: RemoteXPCConnection
    let indigo: RemoteXPCConnection
    let ports: [String: Int]
    let tunnelMs: Int, serviceMs: Int
    /// Opened in the background (it takes up to 0.6 s and only pings need it); nil until then, or after close.
    private let probeSlot = Locked<(probe: RemoteXPCConnection?, closed: Bool)>((nil, false))
    var probe: RemoteXPCConnection? { probeSlot.value.probe }

    private init(id: Int, tunnel: CoreDeviceTunnel, rsd: RemoteXPCConnection, indigo: RemoteXPCConnection, ports: [String: Int], tunnelMs: Int, serviceMs: Int) {
        self.id = id; self.tunnel = tunnel; self.rsd = rsd; self.indigo = indigo; self.ports = ports
        self.tunnelMs = tunnelMs; self.serviceMs = serviceMs
    }

    static func open(udid: String, id: Int) async throws -> HIDLink {
        let clock = ContinuousClock()
        let t0 = clock.now
        let tunnel = try await CoreDeviceTunnel.open(udid: udid)
        do {
            let (rsd, ports, peerUDID) = try await connectRSD(tunnel)
            let t1 = clock.now
            // The device on the far end of the tunnel must be the one asked for, or no input goes through it.
            if let peerUDID, peerUDID != udid {
                rsd.close()
                hidLog.error("fast touch asked for \(udid, privacy: .public) but the tunnel leads to \(peerUDID, privacy: .public): refused")
                throw HubError("Fast touch reached another device (\(peerUDID)) instead of \(udid); it stays off.")
            }
            if peerUDID == nil { hidLog.info("fast touch for \(udid, privacy: .public): the device did not say its UDID in the handshake") }
            guard let port = ports[CoreDeviceProtocol.indigoService] else {
                rsd.close()
                throw HubError("The device does not offer its HID service. Turn on Developer Mode, and open Xcode's Devices window once so the developer disk image is mounted.")
            }
            let indigo = RemoteXPCConnection(host: tunnel.address, port: port, name: "indigo HID")
            do { try await indigo.open() } catch { rsd.close(); throw error }
            let link = HIDLink(id: id, tunnel: tunnel, rsd: rsd, indigo: indigo, ports: ports,
                               tunnelMs: (t1 - t0).milliseconds, serviceMs: (clock.now - t1).milliseconds)
            if let p = ports[CoreDeviceProtocol.universalHIDService] { link.openProbe(port: p) }
            return link
        } catch {
            await tunnel.close()
            throw error
        }
    }

    /// Without the probe, a ping only proves the app is alive.
    private func openProbe(port: Int) {
        let c = RemoteXPCConnection(host: tunnel.address, port: port, name: "universal HID")
        Task {
            let opened = (try? await c.open()) != nil
            let keep = probeSlot.withValue { slot -> Bool in
                guard opened, !slot.closed else { return false }
                slot.probe = c
                return true
            }
            if !keep { c.close() }
        }
    }

    /// The RSD handshake on remoted's port. Right after the tunnel comes up the device may reset that connection and
    /// remoted redials on a new port, so the port is looked up again on every attempt.
    private static func connectRSD(_ tunnel: CoreDeviceTunnel) async throws -> (RemoteXPCConnection, [String: Int], String?) {
        guard let uuid = await CoreDeviceTunnel.remotedUUID() else { throw HubError("Could not read remoted's identity (remotectl dumpstate).") }
        var lastError: Error?
        for attempt in 0..<5 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
            for port in await tunnel.rsdPorts() {
                let c = RemoteXPCConnection(host: tunnel.address, port: port, name: "RSD")
                do {
                    try await c.open()
                    try await c.send(CoreDeviceProtocol.rsdHandshake(uuid: uuid))
                    let peer = try await c.nextMessage(timeout: 10)
                    return (c, CoreDeviceProtocol.servicePorts(peerInfo: peer), CoreDeviceProtocol.peerUDID(peerInfo: peer))
                } catch {
                    lastError = error
                    c.close()
                }
            }
        }
        throw lastError ?? HubError("Could not find remoted's RSD connection on the tunnel to [\(tunnel.address)].")
    }

    func close() async {
        // The device handles events asynchronously: closing a live connection at once can drop the last one.
        if !indigo.isClosed { try? await Task.sleep(for: .milliseconds(100)) }
        indigo.close()
        probeSlot.withValue { slot in slot.closed = true; return slot.probe }?.close()
        rsd.close()
        await tunnel.close()
    }
}

/// Fast touch for one device, inside the app: keeps the CoreDevice tunnel and the Indigo HID service open, so a tap
/// takes about 30 ms. Reports "not ready" while it connects, and reconnects (with backoff) when the tunnel drops. The
/// other CoreDevice services (CoreDeviceServices.swift) ride on the same tunnel.
///
/// Requests run in order on one worker. Live touches (`stream`) need no answer; when moves back up, only the newest
/// move of a touch is sent. Positions are 0...1 in the panel's native portrait orientation.
final class CoreDeviceHID: TouchInjector, @unchecked Sendable {
    let udid: String
    let deviceName: String
    var injectorName: String { "fast touch (CoreDevice)" }

    private enum Op {
        case tap(x: Double, y: Double, hold: Double)
        case path([NativeTouch.Point], edge: Int)
        case button(page: Int, code: Int, hold: Double)
        case keys([KeyStroke])
        case down(touch: Int, x: Double, y: Double, edge: Int)
        case move(touch: Int, x: Double, y: Double)
        case up(touch: Int, x: Double, y: Double)
        case cancel(touch: Int)
        case reconnect(reason: String, link: Int)

        var name: String {
            switch self {
            case .tap: "tap"
            case .path: "path"
            case .button: "button"
            case .keys: "keys"
            case .down: "down"
            case .move: "move"
            case .up: "up"
            case .cancel: "cancel"
            case .reconnect: "reconnect"
            }
        }
    }

    private struct Job {
        var op: Op
        /// Milliseconds the request took, for requests that wait for an answer.
        var reply: Once<Double>?
    }

    private let lock = NSLock()
    private var ready = false
    private var stopped = true
    private var jobs: [Job] = []
    private var wake: CheckedContinuation<Void, Never>?
    private var link: HIDLink?
    private var linkCount = 0
    private var worker: Task<Void, Never>?
    private(set) var status = "Starting"
    /// Called on any thread when the status changes.
    var onStatus: (@Sendable (String, Bool) -> Void)?

    /// Worker only: each live touch's last position and edge, to resume after a reconnect and to lift on cancel.
    private var touches: [Int: (x: Double, y: Double, edge: Int)] = [:]

    init(udid: String, deviceName: String) {
        self.udid = udid
        self.deviceName = deviceName
    }

    func isReady() async -> Bool { lock.withLock { ready } }

    /// The open tunnel and its service ports, for the other CoreDevice services.
    func endpoint() throws -> CoreDeviceEndpoint {
        guard let l = currentLink, lock.withLock({ ready }) else { throw HubError(lock.withLock { status }) }
        return CoreDeviceEndpoint(address: l.tunnel.address, ports: l.ports)
    }

    func start() {
        let begin = lock.withLock { () -> Bool in
            guard stopped else { return false }
            stopped = false
            return true
        }
        guard begin else { return }
        worker = Task.detached(priority: .userInitiated) { [self] in await run() }
    }

    func stop() {
        let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            stopped = true; ready = false
            defer { wake = nil }
            return wake
        }
        w?.resume()
        worker?.cancel()
        failAll("Fast touch stopped.")
    }

    private var isStopped: Bool { lock.withLock { stopped } }
    private var currentLink: HIDLink? { lock.withLock { link } }

    private func setStatus(_ s: String, ready r: Bool) {
        lock.withLock { status = s; ready = r }
        onStatus?(s, r)
    }

    // MARK: Worker

    private func run() async {
        var failures = 0
        while !isStopped {
            if currentLink == nil {
                setStatus("Connecting to \(deviceName)", ready: false)
                do {
                    let l = try await openLink()
                    failures = 0
                    hidLog.info("fast touch ready for \(self.deviceName, privacy: .public) (\(self.udid, privacy: .public), tunnel [\(l.tunnel.address, privacy: .public)]): tunnel \(l.tunnelMs) ms, service \(l.serviceMs) ms")
                    setStatus("Fast touch ready", ready: true)
                } catch {
                    failures += 1
                    hidLog.error("fast touch for \(self.deviceName, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    failAll("Fast touch can't reach \(deviceName).")
                    let delay = min(60, 1 << min(failures, 6))
                    setStatus("Fast touch can't reach \(deviceName). Check Developer Mode and pairing. Retrying in \(delay) s", ready: false)
                    try? await Task.sleep(for: .seconds(delay))
                    continue
                }
            }
            guard let job = await nextJob() else { break }
            await perform(job)
        }
        await closeLink()
    }

    private func openLink() async throws -> HIDLink {
        let id = lock.withLock { linkCount += 1; return linkCount }
        let l = try await HIDLink.open(udid: udid, id: id)
        let keep = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            link = l
            return true
        }
        if !keep { await l.close(); throw HubError("Fast touch stopped.") }
        return l
    }

    private func closeLink() async {
        let l = lock.withLock { () -> HIDLink? in defer { link = nil }; return link }
        await l?.close()
    }

    /// Closes the tunnel and opens it again (Wi-Fi dropped, the Mac slept); live touches keep queueing meanwhile.
    private func reopen(_ reason: String) async throws {
        let started = ContinuousClock.now
        await closeLink()
        _ = try await openLink()
        hidLog.info("fast touch for \(self.deviceName, privacy: .public) reconnected its tunnel in \((ContinuousClock.now - started).milliseconds) ms (\(reason, privacy: .public))")
    }

    private func nextJob() async -> Job? {
        while true {
            let (job, done) = lock.withLock { () -> (Job?, Bool) in
                guard !stopped else { return (nil, true) }
                guard !jobs.isEmpty else { return (nil, false) }
                var job = jobs.removeFirst()
                // Moves backed up: only the newest position of this touch matters (an up carries its own position).
                if case .move(let touch, _, _) = job.op {
                    while let next = jobs.first, case .move(let t, _, _) = next.op, t == touch { job = jobs.removeFirst() }
                }
                return (job, false)
            }
            if done { return nil }
            if let job { return job }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let now = lock.withLock { () -> Bool in
                    if stopped || !jobs.isEmpty { return true }
                    wake = c
                    return false
                }
                if now { c.resume() }
            }
        }
    }

    private func enqueue(_ job: Job, first: Bool = false) {
        let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            if first { jobs.insert(job, at: 0) } else { jobs.append(job) }
            defer { wake = nil }
            return wake
        }
        w?.resume()
    }

    private func failAll(_ message: String) {
        let pending = lock.withLock { () -> [Job] in defer { jobs.removeAll() }; return jobs }
        for j in pending { j.reply?.fail(HubError(message)) }
    }

    private func perform(_ job: Job) async {
        let started = ContinuousClock.now
        do {
            do {
                try await send(job.op)
            } catch is RemoteXPCLinkError {
                if case .reconnect = job.op { throw HubError("reconnecting failed") }
                // The tunnel dropped: open it again once and retry.
                try await reopen("send failed")
                var op = job.op
                // The device forgot the finger: put it down again where it is now.
                if case .move(let t, let x, let y) = op { op = .down(touch: t, x: x, y: y, edge: touches[t]?.edge ?? 0) }
                if case .up = op {} else { try await send(op) }
            }
            job.reply?.succeed(Double((ContinuousClock.now - started).microseconds) / 1000)
        } catch {
            job.reply?.fail(HubError("Fast touch failed: \(error.localizedDescription)"))
        }
    }

    /// Sends one operation's HID events on the open link.
    private func send(_ op: Op) async throws {
        guard let l = currentLink else { throw RemoteXPCLinkError("not connected") }
        func finger(_ x: Double, _ y: Double, _ phase: CoreDeviceProtocol.TouchPhase, edge: Int = 0) async throws {
            try await l.indigo.send(CoreDeviceProtocol.digitizer(x: x, y: y, phase: phase, edge: edge))
        }
        switch op {
        case .tap(let x, let y, let hold):
            try await finger(x, y, .start)
            try await Task.sleep(for: .seconds(hold))
            try await finger(x, y, .end)
        case .path(let points, let edge):
            guard let last = points.last else { return }
            let start = ContinuousClock.now
            for (i, p) in points.enumerated() {
                try await Task.sleep(until: start + .milliseconds(p.ms), clock: .continuous)
                try await finger(p.x, p.y, i == 0 ? .start : .position, edge: edge)
            }
            try await finger(last.x, last.y, .end, edge: edge)
        case .button(let page, let code, let hold):
            try await l.indigo.send(CoreDeviceProtocol.button(page: page, code: code, state: .down))
            try await Task.sleep(for: .seconds(hold))
            try await l.indigo.send(CoreDeviceProtocol.button(page: page, code: code, state: .up))
        case .keys(let strokes):
            // Keys are Indigo button events on the keyboard page. A short hold, like a finger on a key, so fast
            // repeats of one letter are not merged.
            func key(_ usage: Int, _ state: CoreDeviceProtocol.ButtonState) async throws {
                try await l.indigo.send(CoreDeviceProtocol.button(page: HIDKeyboard.usagePage, code: usage, state: state))
            }
            for k in strokes {
                for m in k.modifiers { try await key(m, .down) }
                try await key(k.usage, .down)
                try await Task.sleep(for: .milliseconds(Self.keyHoldMs))
                try await key(k.usage, .up)
                for m in k.modifiers.reversed() { try await key(m, .up) }
                try await Task.sleep(for: .milliseconds(Self.keyGapMs))
            }
        case .down(let t, let x, let y, let edge):
            touches[t] = (x, y, edge)
            try await finger(x, y, .start, edge: edge)
        case .move(let t, let x, let y):
            let edge = touches[t]?.edge ?? 0
            touches[t] = (x, y, edge)
            try await finger(x, y, .position, edge: edge)
        case .up(let t, let x, let y):
            let edge = touches.removeValue(forKey: t)?.edge ?? 0
            try await finger(x, y, .end, edge: edge)
        case .cancel(let t):
            if let last = touches.removeValue(forKey: t) { try await finger(last.x, last.y, .end, edge: last.edge) }
        case .reconnect(let reason, let id):
            // A ping found this link stale; a newer one is already open when the ids differ.
            if l.id == id { try await reopen(reason) }
        }
    }

    // MARK: Requests

    /// Queues an operation and waits for it to be sent (or a timeout, after which a late answer is ignored).
    private func request(_ op: Op, timeout: Double) async throws {
        guard !isStopped else { throw HubError("Fast touch is not running.") }
        let started = ContinuousClock.now
        let reply = Once<Double>()
        enqueue(Job(op: op, reply: reply))
        let ms = try await reply.wait(timeout: timeout, timeoutError: HubError("Fast touch did not answer."))
        hidLog.info("input \(op.name, privacy: .public) to \(self.deviceName, privacy: .public) (\(self.udid, privacy: .public)) via coredevice in \((ContinuousClock.now - started).milliseconds) ms (sending \(ms, format: .fixed(precision: 1)) ms)")
    }

    /// One live touch event, fire and forget: no answer, in order, never blocks the caller. The body is
    /// LiveTouchWire's: op down, move, up or cancel; touch; x and y; edge on down.
    func stream(_ body: [String: JSONValue]) {
        guard lock.withLock({ ready }), let name = body["op"]?.stringValue else { return }
        let touch = body["touch"]?.intValue ?? 0
        let x = body["x"]?.doubleValue ?? 0, y = body["y"]?.doubleValue ?? 0
        let op: Op
        switch name {
        case "down": op = .down(touch: touch, x: x, y: y, edge: body["edge"]?.intValue ?? 0)
        case "move": op = .move(touch: touch, x: x, y: y)
        case "up": op = .up(touch: touch, x: x, y: y)
        case "cancel": op = .cancel(touch: touch)
        default: return
        }
        enqueue(Job(op: op))
    }

    /// A real round trip to the device. No answer in 0.7 s: the tunnel is half dead, so it is reopened before the next
    /// gesture (ahead of anything queued).
    func checkAlive() async {
        guard lock.withLock({ ready }), let l = currentLink, let probe = l.probe else { return }
        do {
            _ = try await probe.request(CoreDeviceProtocol.connectedServicesRequest, timeout: 0.7)
        } catch {
            hidLog.info("fast touch for \(self.deviceName, privacy: .public): tunnel went stale, reconnecting")
            enqueue(Job(op: .reconnect(reason: "ping got no answer", link: l.id)), first: true)
        }
    }

    // TouchInjector

    func tap(nx: Double, ny: Double, hold: Double) async throws {
        try await request(.tap(x: nx, y: ny, hold: hold), timeout: hold + 1)
    }

    func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws {
        let total = (points.last?.ms ?? 0) / 1000
        try await request(.path(points, edge: edge.rawValue), timeout: total + 1)
    }

    func button(_ name: HIDButton, hold: Double) async throws {
        try await request(.button(page: name.usage.page, code: name.usage.code, hold: hold), timeout: hold + 1)
    }

    static let keyHoldMs = 12, keyGapMs = 8

    func keys(_ strokes: [KeyStroke]) async throws {
        let seconds = Double(strokes.count * (Self.keyHoldMs + Self.keyGapMs)) / 1000
        try await request(.keys(strokes), timeout: seconds + 1)
    }
}

extension Duration {
    var milliseconds: Int { Int(components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000) }
    var microseconds: Int { Int(components.seconds * 1_000_000 + components.attoseconds / 1_000_000_000_000) }
}
