import Foundation
import Network
import MirrorHowlKit

/// The device's CoreDevice services besides touch, over fast touch's tunnel: launching and listing apps, screenshots,
/// the clipboard, the lock state, the interface orientation and rotation. Each request opens its own connection to
/// the service and closes it after the answer (opening takes about 50 ms, and the Mac asks every few seconds at most),
/// so nothing goes stale between requests. The messages are in MirrorHowlKit's CoreDeviceRequests.swift.
final class CoreDeviceServices: DeviceServices, Sendable {
    let hid: CoreDeviceHID

    init(hid: CoreDeviceHID) { self.hid = hid }

    private func port(_ service: String) throws -> (address: String, port: Int) {
        let e = try hid.endpoint()
        guard let port = e.ports[service] else {
            throw HubError("The device does not offer \(service). Open Xcode's Devices window once so its developer disk image is mounted.")
        }
        return (e.address, port)
    }

    /// One RemoteXPC connection for `body`, closed afterwards.
    private func xpc<T: Sendable>(_ service: String, _ body: (RemoteXPCConnection) async throws -> T) async throws -> T {
        let (address, port) = try port(service)
        let c = RemoteXPCConnection(host: address, port: port, name: service.components(separatedBy: ".").last ?? service)
        defer { c.close() }
        try await c.open()
        return try await body(c)
    }

    /// A CoreDevice action and its output.
    private func invoke(_ service: String, _ feature: String, _ input: XPCValue, action: String? = nil, timeout: Double = 10) async throws -> XPCValue {
        try await xpc(service) { c in
            try CoreDeviceProtocol.output(try await c.request(CoreDeviceProtocol.invoke(feature: feature, input: input, action: action), timeout: timeout))
        }
    }

    // MARK: DeviceServices

    func launchApp(bundleId: String) async throws {
        _ = try await invoke(CoreDeviceProtocol.appService, CoreDeviceProtocol.launchFeature, CoreDeviceProtocol.launchInput(bundleId: bundleId))
    }

    func installedApps() async throws -> [InstalledApp] {
        async let processes = try? invoke(CoreDeviceProtocol.appService, CoreDeviceProtocol.listProcessesFeature, .dictionary([]))
        let elements: [XPCValue] = try await xpc(CoreDeviceProtocol.appService) { c in
            try await c.send(CoreDeviceProtocol.streamInvoke(feature: CoreDeviceProtocol.streamAppListFeature, input: CoreDeviceProtocol.appListInput),
                             wantingReply: true)
            var all: [XPCValue] = []
            while true {
                switch try CoreDeviceProtocol.streamEvent(try await c.nextMessage(timeout: 10)) {
                case .elements(let batch): all += batch
                case .finished: return all
                }
            }
        }
        return CoreDeviceProtocol.installedApps(elements, processes: await processes)
    }

    func clipboardText() async throws -> String? {
        try await xpc(CoreDeviceProtocol.pasteboardService) { c in
            CoreDeviceProtocol.pasteboardText(try await c.request(CoreDeviceProtocol.pasteboardRead, timeout: 10))
        }
    }

    func setClipboardText(_ text: String) async throws {
        _ = try await xpc(CoreDeviceProtocol.pasteboardService) { c in
            try await c.request(CoreDeviceProtocol.pasteboardWrite(text: text), timeout: 10)
        }
    }

    func screenshotPNG() async throws -> Data {
        let output = try await invoke(CoreDeviceProtocol.screenCaptureService, CoreDeviceProtocol.screenshotFeature, CoreDeviceProtocol.screenshotInput,
                                      action: CoreDeviceProtocol.screenshotAction, timeout: 20)
        guard let png = CoreDeviceProtocol.screenshotPNG(output) else { throw HubError("The device sent no screenshot.") }
        return png
    }

    func isLocked() async throws -> Bool {
        try await xpc(CoreDeviceProtocol.notificationProxyService) { c in
            try await c.send(CoreDeviceProtocol.lockStateRequest, wantingReply: true)
            // Only the answer about the lock state counts (the proxy may relay other notifications first).
            for _ in 0..<8 {
                if let locked = try CoreDeviceProtocol.lockState(try await c.nextMessage(timeout: 5)) { return locked }
            }
            throw HubError("The device did not say whether it is locked.")
        }
    }

    func deviceOrientation() async throws -> DeviceOrientationState {
        let output = try await invoke(CoreDeviceProtocol.deviceInfoService, CoreDeviceProtocol.displayInfoFeature, .dictionary([]))
        if let o = output["orientation"] { inputLog.info("rotation: device \(String(describing: o), privacy: .public)") }
        guard let state = CoreDeviceProtocol.deviceOrientation(output) else { throw HubError("The device did not say how it is turned.") }
        return state
    }

    @discardableResult
    func rotate(_ step: RotationStep) async throws -> DeviceOrientationState {
        try await xpc(CoreDeviceProtocol.deviceControlService) { c in
            let reply = try await c.request(CoreDeviceProtocol.rotateRequest(step), timeout: 5)
            // The answer is the device's orientation after the turn: unchanged means the device ignored it (iPhone).
            inputLog.info("rotation: rotate \(step.rawValue, privacy: .public) -> \(String(describing: reply), privacy: .public)")
            guard let state = CoreDeviceProtocol.deviceOrientation(reply) else {
                throw HubError("The device did not turn.")
            }
            return state
        }
    }

    /// SpringBoard's interface orientation, from its lockdown service (plists, not RemoteXPC).
    func interfaceOrientation() async throws -> InterfaceOrientation {
        let (address, port) = try port(CoreDeviceProtocol.springBoardService)
        let c = PlistConnection(host: address, port: port)
        defer { c.close() }
        try await c.open()
        try await c.send(CoreDeviceProtocol.rsdCheckin)
        _ = try await c.next(timeout: 5) // RSDCheckin
        let started = try await c.next(timeout: 5) // StartService
        if let error = started["Error"] as? String { throw HubError("SpringBoard did not start: \(error)") }
        try await c.send(CoreDeviceProtocol.interfaceOrientationRequest)
        guard let o = CoreDeviceProtocol.interfaceOrientation(try await c.next(timeout: 5)) else {
            throw HubError("SpringBoard did not say how the screen is turned.")
        }
        return o
    }
}

/// A lockdown service over the tunnel: XML plists, each after a 4-byte big-endian length. One caller at a time.
final class PlistConnection: @unchecked Sendable {
    private let conn: NWConnection
    private let queue = DispatchQueue(label: "mirrorhowl.plist")
    private var buffer = Data()

    init(host: String, port: Int) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 3
        conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? .any,
                            using: NWParameters(tls: nil, tcp: tcp))
    }

    func open() async throws {
        let ready = Once<Bool>()
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.succeed(true)
            case .failed(let e), .waiting(let e): ready.fail(e)
            case .cancelled: ready.fail(HubError("SpringBoard's connection closed."))
            default: break
            }
        }
        conn.start(queue: queue)
        _ = try await ready.wait(timeout: 3, timeoutError: HubError("SpringBoard did not answer."))
    }

    func send(_ dict: [String: String]) async throws {
        let data = try CoreDeviceProtocol.plistFrame(dict)
        let sent = Once<Bool>()
        conn.send(content: data, completion: .contentProcessed { e in if let e { sent.fail(e) } else { sent.succeed(true) } })
        _ = try await sent.wait(timeout: 3, timeoutError: HubError("SpringBoard did not take the request."))
    }

    func next(timeout: Double) async throws -> [String: Any] {
        while true {
            if let plist = try CoreDeviceProtocol.nextPlist(&buffer) { return plist }
            let chunk = Once<Data>()
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                if let data, !data.isEmpty { chunk.succeed(data) } else { chunk.fail(error ?? HubError("SpringBoard closed the connection.")) }
            }
            buffer += try await chunk.wait(timeout: timeout, timeoutError: HubError("SpringBoard did not answer."))
        }
    }

    func close() { conn.cancel() }
}
