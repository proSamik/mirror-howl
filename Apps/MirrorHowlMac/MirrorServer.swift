import Foundation
import Network
import os
import MirrorHowlKit

/// Connection log: Console, subsystem MirrorHowl, category network.
let networkLog = Logger(subsystem: "MirrorHowl", category: "network")

/// One TCP connection from an iPad (its app or its broadcast extension).
final class PeerConnection: @unchecked Sendable, Identifiable {
    let id = UUID()
    let connection: NWConnection
    private let queue: DispatchQueue
    private var parser = FrameParser()
    private let lock = NSLock()
    private var _deviceId: String?
    private var _role: PeerRole?
    private var _screen: H264Decoder?
    private var _camera: H264Decoder?
    private var _fileReceiver: FileReceiver?
    private var lastReceived = Date()
    private var timer: DispatchSourceTimer?
    private var _clock = ClockSync()
    private var _path = "unknown"

    /// device clock − Mac clock, from ping/pong (for glass-to-glass latency).
    var clockSync: ClockSync { lock.withLock { _clock } }
    /// "peer-to-peer (awdl0)" or "Wi-Fi (en0)".
    var pathDescription: String { lock.withLock { _path } }

    /// A pong: echo of our ping time plus the device clock.
    func handlePong(_ payload: Data) {
        let now = MonoClock.nowMicros()
        guard let (sent, device) = PingPayload.parsePong(payload), let device else { return }
        lock.withLock { _clock.add(macSent: sent, macReceived: now, device: device) }
    }

    var onFrame: (@Sendable (PeerConnection, Frame) -> Void)?
    var onClose: (@Sendable (PeerConnection) -> Void)?

    init(_ connection: NWConnection) {
        self.connection = connection
        self.queue = DispatchQueue(label: "mirrorhowl.peer")
    }

    var deviceId: String? { lock.withLock { _deviceId } }
    var role: PeerRole? { lock.withLock { _role } }
    /// What the device app said it understands in its hello (`MirrorProtocol.featurePeers`).
    private var _features: Set<String> = []
    var features: Set<String> {
        get { lock.withLock { _features } }
        set { lock.withLock { _features = newValue } }
    }
    /// What the Mac last sent as `peerList` and `peerCredentials` (sent again only when it changes).
    var lastPeerMessages: [MessageType: Data] {
        get { lock.withLock { _lastPeerMessages } }
        set { lock.withLock { _lastPeerMessages = newValue } }
    }
    private var _lastPeerMessages: [MessageType: Data] = [:]

    // Reading pauses while files this device sends through the Mac wait to go out to a slower device (relay).
    private var _readingPaused = false
    private var _receiveWaiting = false

    func pauseReading() { lock.withLock { _readingPaused = true } }

    func resumeReading() {
        let go = lock.withLock { () -> Bool in
            _readingPaused = false
            defer { _receiveWaiting = false }
            return _receiveWaiting
        }
        if go { queue.async { self.receive() } }
    }
    var isAuthenticated: Bool { deviceId != nil }
    var remoteHost: String? { NetworkAddresses.hostString(connection.currentPath?.remoteEndpoint ?? connection.endpoint) }

    /// Marks the peer trusted and routes its video to these decoders.
    func authenticate(deviceId: String, role: PeerRole, screen: H264Decoder, camera: H264Decoder) {
        lock.withLock {
            _deviceId = deviceId
            _role = role
            _screen = screen
            _camera = camera
        }
    }

    /// Receives files from the iPad app. Only used on this peer's queue (frames arrive there).
    func setFileReceiver(_ receiver: FileReceiver?) { lock.withLock { _fileReceiver = receiver } }
    var fileReceiver: FileReceiver? { lock.withLock { _fileReceiver } }

    func decoder(for channel: Channel) -> H264Decoder? {
        lock.withLock {
            switch channel {
            case .screen: return _screen
            case .camera: return _camera
            case .control, .file: return nil
            }
        }
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                let path = PathKind.describe(self.connection.currentPath)
                self.lock.withLock { self._path = path }
                networkLog.info("peer connected over \(path, privacy: .public)")
            case .failed, .cancelled: self.finish()
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
        // Ping every 2 s (first after 0.5 s) for the clock offset; drop the peer after 20 s of silence.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 2)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            // Not read while paused for a relay: the silence is ours, not the device's.
            if self.lock.withLock({ self._readingPaused }) { self.lastReceived = Date() }
            if Date().timeIntervalSince(self.lastReceived) > 20 { self.close(); return }
            self.send(Frame(type: .ping, payload: PingPayload.ping()))
        }
        t.resume()
        timer = t
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.lastReceived = Date()
                do {
                    // A trusted device may speak a newer protocol: unknown messages are skipped, logged once each.
                    self.parser.skipsUnknown = self.isAuthenticated
                    let known = self.parser.skippedTypes
                    for frame in try self.parser.append(data) { self.onFrame?(self, frame) }
                    for t in self.parser.skippedTypes.subtracting(known) {
                        networkLog.info("skipping unknown message type 0x\(String(t, radix: 16), privacy: .public) from \(self.deviceId ?? "?", privacy: .public)")
                    }
                } catch {
                    self.close()
                    return
                }
            }
            if isComplete || error != nil { self.close(); return }
            let paused = self.lock.withLock { () -> Bool in
                if self._readingPaused { self._receiveWaiting = true }
                return self._readingPaused
            }
            if !paused { self.receive() }
        }
    }

    func send(_ frame: Frame) {
        connection.send(content: frame.encoded(), completion: .contentProcessed { _ in })
    }

    /// Sends and calls `done` once the network stack took the bytes (or the connection ended).
    func send(_ frame: Frame, done: @escaping @Sendable () -> Void) {
        connection.send(content: frame.encoded(), completion: .contentProcessed { _ in done() })
    }

    /// Sends and waits until the network stack took the bytes (back pressure for file chunks).
    func sendAsync(_ frame: Frame) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            // NWConnection calls the completion exactly once, also when the connection is cancelled.
            connection.send(content: frame.encoded(), completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    /// Asks for config and keyframe on a channel, at most once per `minInterval` (1 s; 300 ms for UDP losses).
    func requestKeyframe(channel: Channel, minInterval: TimeInterval = 1) {
        let now = Date()
        let send = lock.withLock { () -> Bool in
            guard now.timeIntervalSince(lastKeyframeRequest[channel] ?? .distantPast) > minInterval else { return false }
            lastKeyframeRequest[channel] = now
            return true
        }
        if send { self.send(Frame(type: .requestKeyframe, channel: channel)) }
    }
    private var lastKeyframeRequest: [Channel: Date] = [:]

    /// The device said goodbye before closing (a close without one is a crash, a kill or the network).
    private var _saidGoodbye = false
    var saidGoodbye: Bool { lock.withLock { _saidGoodbye } }
    func markGoodbye() { lock.withLock { _saidGoodbye = true } }
    /// Last UDP loss reported to the device, percent, per channel (for stall logs).
    private var _udpLoss: [UInt8: Double] = [:]
    func noteUDPLoss(channel: UInt8, percent: Double) { lock.withLock { _udpLoss[channel] = percent } }
    func udpLoss(_ channel: Channel) -> Double? { lock.withLock { _udpLoss[channel.rawValue] } }

    /// When video last came over UDP, per channel.
    private var lastUDPVideo: [Channel: Date] = [:]
    func noteUDPVideo(channel: Channel) { lock.withLock { lastUDPVideo[channel] = Date() } }
    /// "UDP" while video arrives over UDP, else "TCP".
    func transport(_ channel: Channel) -> String {
        lock.withLock { Date().timeIntervalSince(lastUDPVideo[channel] ?? .distantPast) < 2 ? "UDP" : "TCP" }
    }

    func sendAndClose(_ frame: Frame) {
        connection.send(content: frame.encoded(), completion: .contentProcessed { [weak self] _ in self?.close() })
    }

    func close() { connection.cancel() }

    private var finished = false
    private func finish() {
        let first = lock.withLock { () -> Bool in defer { finished = true }; return !finished }
        guard first else { return }
        timer?.cancel()
        timer = nil
        queue.async { [weak self] in self?.fileReceiver?.cancelAll() }
        onClose?(self)
    }
}

/// Advertises `_devmirror._tcp` with Bonjour and accepts iPad connections.
final class MirrorServer: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "mirrorhowl.listener")
    let serviceName: String

    var onStateChange: (@Sendable (String) -> Void)?
    var onNewPeer: (@Sendable (PeerConnection) -> Void)?

    /// The Mac's id in the advert's TXT record (`id`), so a pairing link can find this Mac by Bonjour.
    let macId: String

    init(serviceName: String, macId: String) {
        self.serviceName = serviceName
        self.macId = macId
    }

    /// The TCP port devices connect to (for the pairing link), once listening.
    var port: UInt16? { listener?.port?.rawValue }

    func start() throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true // no Nagle
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        // Advertise and accept over peer-to-peer Wi-Fi (AWDL) too, like Continuity.
        params.includePeerToPeer = true
        // A fixed port, so a device that remembers the last address and port finds the Mac again after a relaunch
        // (Android's NSD can be slow); any free port when it is taken.
        let listener: NWListener
        if let fixed = try? NWListener(using: params, on: NWEndpoint.Port(rawValue: MirrorProtocol.defaultListenerPort)!) {
            listener = fixed
        } else {
            listener = try NWListener(using: params)
        }
        var txt = NWTXTRecord()
        txt["id"] = macId
        listener.service = NWListener.Service(name: serviceName, type: MirrorProtocol.bonjourType, txtRecord: txt)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                networkLog.info("listening on port \(listener.port?.rawValue ?? 0), advertised over the Wi-Fi network and peer-to-peer (AWDL)")
                self?.onStateChange?("Waiting for devices on port \(listener.port?.rawValue ?? 0)")
            case .failed(let e): networkLog.error("listener: \(e.localizedDescription, privacy: .public)"); self?.onStateChange?("Devices can't find this Mac right now. Check that Wi-Fi is on.")
            case .waiting(let e): networkLog.info("listener waiting: \(e.localizedDescription, privacy: .public)"); self?.onStateChange?("Waiting for the network")
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            networkLog.info("accepted connection from \(String(describing: connection.endpoint), privacy: .public)")
            let peer = PeerConnection(connection)
            self?.onNewPeer?(peer)
            peer.start()
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() { listener?.cancel(); listener = nil }
}
