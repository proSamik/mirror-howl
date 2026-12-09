import AppKit
import Foundation
import Observation
import MirrorKit

/// The Mac app's state: pairing, connected iPads and the MCP server.
@MainActor
@Observable
final class MacModel {
    static let macName = Host.current().localizedName ?? "Mac"

    var listenerStatus = "Starting"
    private(set) var pairing: PairingBook
    var devices: [DeviceController] = []
    var selectedDeviceId: String?
    var showPairing = false
    /// ⌥⌘D in Debug builds: stream and input numbers over the screen.
    var showDebugOverlay = false
    /// Feedback when no iPad is selected (otherwise the device's toast is used).
    var toast: String?
    let mcp = MCPHost()
    let appLock = AppLock()
    let macCamera = MacCamera()
    /// Files received from iPads, newest first.
    var received: [ReceivedFileInfo] = []
    var autoStartSharing: Bool = UserDefaults.standard.object(forKey: "autoStartSharing") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoStartSharing, forKey: "autoStartSharing")
            for d in devices { d.autoStartSharing = autoStartSharing }
        }
    }

    /// Connection setting: devices connect peer-to-peer (default) or through the Wi-Fi router. Sent to devices at
    /// connect and when it changes.
    var connectionMode: ConnectionMode = UserDefaults.standard.string(forKey: "connectionMode").flatMap(ConnectionMode.init(rawValue:)) ?? .direct {
        didSet {
            UserDefaults.standard.set(connectionMode.rawValue, forKey: "connectionMode")
            networkLog.info("connection setting: \(self.connectionMode.rawValue, privacy: .public)")
            for peer in peers.values where peer.isAuthenticated { peer.send(.json(.connectionMode, ConnectionPreference(mode: connectionMode))) }
        }
    }

    @ObservationIgnored private var server: MirrorServer?
    @ObservationIgnored private let udpVideo = UDPVideoServer()
    @ObservationIgnored private var peers: [UUID: PeerConnection] = [:]

    init() {
        let saved = UserDefaults.standard.data(forKey: "pairedDevices").flatMap { try? JSONDecoder().decode([PairedDevice].self, from: $0) } ?? []
        pairing = PairingBook(devices: saved)
    }

    // MARK: Windows (one per device, opened when it connects)

    @ObservationIgnored private var windowCounts: [String: Int] = [:]
    @ObservationIgnored private var requestedWindows: Set<String> = []
    @ObservationIgnored private var started = false

    func windowOpened(_ id: String) { windowCounts[id, default: 0] += 1; requestedWindows.remove(id) }
    func windowClosed(_ id: String) { windowCounts[id] = max(0, (windowCounts[id] ?? 1) - 1) }
    func windowRequested(_ id: String) { requestedWindows.insert(id) }
    /// A connected device with no window and none on the way.
    func needsWindow(_ id: String) -> Bool { (windowCounts[id] ?? 0) == 0 && !requestedWindows.contains(id) }

    var selectedDevice: DeviceController? {
        devices.first { $0.id == selectedDeviceId } ?? devices.first
    }

    var connectedDevices: [DeviceController] { devices.filter(\.isConnected) }

    func start() {
        guard !started else { return } // every window calls this
        started = true
        let server = MirrorServer(serviceName: Self.macName)
        server.onStateChange = { status in Task { @MainActor in self.listenerStatus = status } }
        server.onNewPeer = { [weak self] peer in
            peer.onFrame = { [weak self] peer, frame in self?.route(peer, frame) }
            peer.onClose = { [weak self] peer in Task { @MainActor in self?.peerClosed(peer) } }
            Task { @MainActor in self?.peers[peer.id] = peer }
        }
        do {
            try udpVideo.start()
        } catch {
            networkLog.error("UDP video: \(error.localizedDescription, privacy: .public); video stays on TCP")
        }
        do {
            try server.start()
            self.server = server
        } catch {
            networkLog.error("listener: \(error.localizedDescription, privacy: .public)")
            listenerStatus = "Devices can't find this Mac right now. Restart Device Mirroring."
        }
        appLock.start()
        macCamera.start(model: self)
        mcp.onToolCall = { [weak self] tool in self?.noteAgentTool(tool) }
        mcp.start(hub: MacDeviceHub(model: self))
        loadReceived()
        #if DEBUG
        MainThreadWatchdog.shared.start()
        startDemoIfRequested()
        #endif
    }

    // MARK: Received files

    private func loadReceived() {
        guard let folder = try? MacFolders.received(),
              let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                                                                       options: [.skipsHiddenFiles]) else { return }
        received = urls.compactMap { url in
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return ReceivedFileInfo(name: url.lastPathComponent, path: url.path, size: Int64(v?.fileSize ?? 0),
                                    receivedAt: v?.contentModificationDate ?? .distantPast, from: "")
        }.sorted { $0.receivedAt > $1.receivedAt }
    }

    private func fileEvent(_ event: FileReceiver.Event, deviceId: String) {
        guard let device = device(deviceId) else { return }
        switch event {
        case .started(let begin):
            device.incomingTransfer("in-\(begin.transferId)", name: FileNames.sanitize(begin.name))
        case .progress(let id, let got, let total):
            device.updateTransfer("in-\(id)", progress: total > 0 ? Double(got) / Double(total) : 1)
        case .finished(let begin, let url, _):
            device.finishTransfer("in-\(begin.transferId)", status: "Saved in Downloads")
            received.insert(ReceivedFileInfo(name: url.lastPathComponent, path: url.path, size: begin.size, receivedAt: Date(), from: device.name), at: 0)
        case .failed(let id, _, let error, _):
            device.finishTransfer("in-\(id)", status: "Failed: \(error)")
        }
    }

    // MARK: Pairing

    var pairingCode: String? { pairing.code }
    var pairingExpiry: Date? { pairing.codeExpiry }
    var pairedDevices: [PairedDevice] { pairing.devices }

    /// A fresh code (the Pair New Device window shows it).
    func openPairing() {
        pairing.openWindow()
    }

    /// A code for the pairing view, without forcing the pairing screen (it shows by itself when nothing is paired).
    func ensurePairingCode() {
        if pairing.code == nil || (pairing.codeExpiry ?? .distantPast) < Date() { pairing.openWindow() }
    }

    func closePairing() {
        pairing.closeWindow()
        showPairing = false
    }

    func forget(_ deviceId: String) {
        pairing.forget(deviceId: deviceId)
        savePairing()
        for peer in peers.values where peer.deviceId == deviceId {
            peer.sendAndClose(.json(.goodbye, Goodbye(reason: "This Mac forgot this device. Pair again.")))
        }
    }

    private func savePairing() {
        if let data = try? JSONEncoder().encode(pairing.devices) { UserDefaults.standard.set(data, forKey: "pairedDevices") }
    }

    // MARK: Routing (called on the peer's queue)

    private nonisolated func route(_ peer: PeerConnection, _ frame: Frame) {
        if !peer.isAuthenticated {
            switch frame.type {
            case .hello:
                guard let hello = try? frame.decodeJSON(Hello.self) else { networkLog.error("bad hello, closing"); peer.close(); return }
                networkLog.info("hello from \(hello.deviceName, privacy: .public) (\(hello.role.rawValue, privacy: .public)) at \(peer.remoteHost ?? "?", privacy: .public)")
                Task { @MainActor in self.accept(hello, from: peer) }
            case .pairRequest:
                guard let request = try? frame.decodeJSON(PairRequest.self) else { networkLog.error("bad pairRequest, closing"); peer.close(); return }
                networkLog.info("pairRequest from \(request.deviceName, privacy: .public) at \(peer.remoteHost ?? "?", privacy: .public)")
                Task { @MainActor in self.pair(request, from: peer) }
            default:
                networkLog.info("ignored \(String(describing: frame.type), privacy: .public) before authentication")
            }
            return
        }
        switch frame.type {
        case .videoConfig:
            if let config = try? VideoConfig(decoding: frame.payload) { peer.decoder(for: frame.channel)?.configure(config) }
        case .videoFrame:
            if let video = try? VideoFrame(decoding: frame.payload), let decoder = peer.decoder(for: frame.channel), !decoder.decode(video) {
                peer.requestKeyframe(channel: frame.channel)
            }
        case .deviceInfo:
            if let info = try? frame.decodeJSON(DeviceInfo.self), let id = peer.deviceId {
                Task { @MainActor in self.device(id)?.update(info) }
            }
        case .ping:
            peer.send(Frame(type: .pong, payload: PingPayload.pong(echo: frame.payload)))
        case .pong:
            peer.handlePong(frame.payload)
        case .goodbye:
            peer.markGoodbye()
            peer.close()
        case .extensionStatus:
            if let status = try? frame.decodeJSON(ExtensionStatus.self), let id = peer.deviceId {
                Task { @MainActor in self.device(id)?.extensionStatusChanged(status) }
            }
        case .fileBegin, .fileChunk, .fileEnd, .fileCancel:
            guard peer.role == .app, let id = peer.deviceId else { return }
            if peer.fileReceiver == nil, let folder = try? MacFolders.received() {
                peer.setFileReceiver(FileReceiver(directory: folder))
            }
            guard let event = peer.fileReceiver?.handle(frame) else { return }
            switch event {
            case .finished(_, _, let ack): peer.send(.json(.fileAck, ack, channel: .file))
            case .failed(_, _, _, let ack?): peer.send(.json(.fileAck, ack, channel: .file))
            default: break
            }
            Task { @MainActor in self.fileEvent(event, deviceId: id) }
        case .fileAck:
            if let ack = try? frame.decodeJSON(FileAck.self), let id = peer.deviceId {
                Task { @MainActor in self.device(id)?.fileAckReceived(ack) }
            }
        case .cameraCapabilities:
            if let caps = try? frame.decodeJSON(CameraCapabilities.self), let id = peer.deviceId {
                Task { @MainActor in self.device(id)?.cameraCapabilitiesChanged(caps) }
            }
        case .cameraStatus:
            if let status = try? frame.decodeJSON(CameraStatus.self), let id = peer.deviceId {
                Task { @MainActor in self.device(id)?.cameraStatusChanged(status) }
            }
        default:
            break
        }
    }

    private func accept(_ hello: Hello, from peer: PeerConnection) {
        guard hello.protocolVersion == MirrorProtocol.version else {
            peer.sendAndClose(.json(.authResult, AuthResult(ok: false, error: "This app on the device speaks protocol \(hello.protocolVersion), the Mac speaks \(MirrorProtocol.version). Update both apps.")))
            return
        }
        guard let paired = pairing.authenticate(hello) else {
            networkLog.error("rejected hello from \(hello.deviceName, privacy: .public): unknown device or token")
            peer.sendAndClose(.json(.authResult, AuthResult(ok: false, error: "This Mac does not know this device any more. Forget the Mac in Device Mirroring on the device and pair again.")))
            return
        }
        attach(peer, deviceId: paired.deviceId, name: hello.deviceName, role: hello.role)
        peer.send(.json(.authResult, AuthResult(ok: true, macName: Self.macName, connection: connectionMode)))
        offerUDP(peer, token: paired.token, deviceId: paired.deviceId, role: hello.role)
    }

    private func pair(_ request: PairRequest, from peer: PeerConnection) {
        switch pairing.pair(request) {
        case .paired(let device):
            networkLog.info("paired \(device.name, privacy: .public)")
            savePairing()
            showPairing = false
            attach(peer, deviceId: device.deviceId, name: device.name, role: .app)
            peer.send(.json(.pairResult, PairResult(ok: true, token: device.token, macName: Self.macName)))
            offerUDP(peer, token: device.token, deviceId: device.deviceId, role: .app)
        case .rejected(let reason):
            networkLog.error("pairing rejected for \(request.deviceName, privacy: .public): \(reason, privacy: .public)")
            peer.sendAndClose(.json(.pairResult, PairResult(ok: false, error: reason)))
        }
    }

    private func attach(_ peer: PeerConnection, deviceId: String, name: String, role: PeerRole) {
        let controller: DeviceController
        if let existing = device(deviceId) {
            controller = existing
        } else {
            controller = DeviceController(id: deviceId, name: name)
            controller.autoStartSharing = autoStartSharing
            controller.loadZoom()
            controller.loadPresets()
            devices.append(controller)
        }
        if selectedDeviceId == nil { selectedDeviceId = deviceId }
        peer.authenticate(deviceId: deviceId, role: role, screen: controller.screenDecoder, camera: controller.cameraDecoder)
        controller.reofferUDP = { [weak self] peer in self?.reofferUDP(peer) }
        controller.attach(peer, role: role)
    }

    /// After the device is trusted: offer the UDP video path (it keeps TCP if UDP does not get through).
    private func offerUDP(_ peer: PeerConnection, token: String, deviceId: String, role: PeerRole) {
        guard let offer = udpVideo.offer(for: peer, token: token, deviceId: deviceId, role: role) else { return }
        peer.send(.json(.udpOffer, offer))
    }

    /// The stall detector: a fresh UDP session (the device restarts its probes; meanwhile and if they fail, TCP).
    func reofferUDP(_ peer: PeerConnection) {
        guard let id = peer.deviceId, let role = peer.role, let paired = pairing.devices.first(where: { $0.deviceId == id }) else { return }
        udpVideo.remove(peer: peer)
        offerUDP(peer, token: paired.token, deviceId: id, role: role)
    }

    private func peerClosed(_ peer: PeerConnection) {
        udpVideo.remove(peer: peer)
        peers.removeValue(forKey: peer.id)
        guard let id = peer.deviceId, let controller = device(id) else { return }
        controller.detach(peer)
    }

    func device(_ id: String) -> DeviceController? { devices.first { $0.id == id } }

    // MARK: For agents

    func deviceSummaries() -> [DeviceSummary] { connectedDevices.map { $0.summary() } }

    /// Tools that change the screen: watch for a stale stream afterwards.
    static let actionTools: Set<String> = ["system_action", "tap", "tap_element", "double_tap", "long_press", "swipe",
                                           "press_button", "launch_app", "press_shortcut", "type_text"]

    func noteAgentTool(_ name: String) {
        guard Self.actionTools.contains(name) else { return }
        for d in connectedDevices { d.noteAction() }
    }

    func controller(for deviceId: String?) throws -> DeviceController {
        let connected = connectedDevices
        if let deviceId {
            guard let c = connected.first(where: { $0.id == deviceId }) else { throw HubError.unknownDevice(deviceId) }
            return c
        }
        guard !connected.isEmpty else { throw HubError.noDevice }
        if connected.count == 1 { return connected[0] }
        let list = connected.map { "\($0.name) (\($0.family.name)): \($0.id)" }.joined(separator: "; ")
        throw HubError("\(connected.count) devices are connected. Pass device_id, one of: \(list).")
    }
}

/// The DeviceHub the MCP tools use. Hops to the main actor where the devices live.
struct MacDeviceHub: DeviceHub {
    let model: MacModel

    func listDevices() async -> [DeviceSummary] {
        await model.deviceSummaries()
    }

    func screenshot(deviceId: String?, maxWidth: Int?) async throws -> Screenshot {
        try await model.controller(for: deviceId).screenshotPNG(maxWidth: maxWidth)
    }

    func cameraFrame(deviceId: String?, maxWidth: Int?) async throws -> Data {
        try await model.controller(for: deviceId).cameraJPEG(maxWidth: maxWidth)
    }

    func agentBridge(deviceId: String?) async throws -> any AgentBridge {
        try await model.controller(for: deviceId).agentBridge()
    }

    func startScreenShare(deviceId: String?) async throws -> String {
        try await model.controller(for: deviceId).startScreenShare()
    }

    func stopScreenShare(deviceId: String?) async throws -> String {
        try await model.controller(for: deviceId).stopScreenShare()
    }

    func setCamera(deviceId: String?, on: Bool, position: CameraPosition?) async throws -> String {
        try await model.controller(for: deviceId).setCamera(on: on, position: position)
    }

    func sendFile(deviceId: String?, path: String?, name: String?, data: Data?) async throws -> String {
        let device = try await model.controller(for: deviceId)
        if let data {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let url = dir.appendingPathComponent(FileNames.sanitize(name ?? "File"))
            try data.write(to: url)
            return try await device.sendFile(at: url)
        }
        let url = URL(fileURLWithPath: (path! as NSString).expandingTildeInPath)
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw HubError("The Mac app cannot read \(url.path). It is sandboxed: put the file in ~/Downloads, or send name and content_base64.")
        }
        return try await device.sendFile(at: url, name: name)
    }

    func cameraCapabilities(deviceId: String?) async throws -> CameraCapabilities {
        try await model.controller(for: deviceId).requestCameraCapabilities()
    }

    func setCameraSettings(deviceId: String?, settings: CameraSettings) async throws -> CameraCapabilities {
        try await model.controller(for: deviceId).changeCamera(settings)
    }

    func gestureTuning() async -> FastGestureTuning { DeviceController.gestureTuning() }

    func deviceFamily(deviceId: String?) async -> DeviceFamily {
        (try? await model.controller(for: deviceId).family) ?? .ipad
    }

    func receivedFiles() async -> [ReceivedFileInfo] {
        await model.received
    }
}

#if DEBUG
extension MacModel {
    /// Debug-only demo device, for testing mouse and keyboard input on a Mac without an iPad:
    ///   "Device Mirroring" -DMDemoBridge http://127.0.0.1:8100
    /// It shows a generated 1918 x 1322 picture and sends input to the given (fake) WebDriverAgent.
    fileprivate func startDemoIfRequested() {
        guard let raw = UserDefaults.standard.string(forKey: "DMDemoBridge"), let url = URL(string: raw) else { return }
        let device = DeviceController(id: "demo", name: "Demo iPad")
        device.autoStartSharing = false
        devices.append(device)
        selectedDeviceId = device.id
        device.attachDemo(bridgeURL: url)
        if UserDefaults.standard.bool(forKey: "DMSelfTestClick") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(4))
                Self.selfTestClicks()
            }
        }
    }

    /// Sends real mouse events through NSWindow.sendEvent (AppKit hit testing included) at the picture:
    /// a click in the centre, then a drag to the left. The fake WebDriverAgent should get a tap and a swipe.
    static func selfTestClicks() {
        guard let window = NSApp.windows.first(where: { $0.isVisible }), let content = window.contentView,
              let mirror = findMirror(in: content) else { traceInput("self-test: no mirror view found"); return }
        let r = mirror.mapper.contentRect
        // contentRect is top-left based; convert its centre to window coordinates.
        let centreInView = NSPoint(x: r.midX, y: mirror.bounds.height - r.midY)
        let centre = mirror.convert(centreInView, to: nil)
        traceInput("self-test: picture rect \(r), clicking window point \(centre)")
        func send(_ type: NSEvent.EventType, _ p: NSPoint, _ t: TimeInterval) {
            guard let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: t, windowNumber: window.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) else { return }
            window.sendEvent(e)
        }
        let t0 = ProcessInfo.processInfo.systemUptime
        send(.leftMouseDown, centre, t0)
        send(.leftMouseUp, centre, t0 + 0.08)
        let left = NSPoint(x: centre.x - 200, y: centre.y)
        send(.leftMouseDown, centre, t0 + 1)
        send(.leftMouseDragged, left, t0 + 1.2)
        send(.leftMouseUp, left, t0 + 1.3)
    }

    private static func findMirror(in view: NSView) -> MirrorNSView? {
        if let m = view as? MirrorNSView { return m }
        for sub in view.subviews { if let m = findMirror(in: sub) { return m } }
        return nil
    }
}
#endif
