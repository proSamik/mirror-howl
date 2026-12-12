import CryptoKit
import Foundation
import Network
import MirrorHowlKit

// Direct device-to-device links for files, used when the Mac is not reachable (docs/file-sharing.md). A device that
// can receive advertises `_mirrorhowl-peer._tcp` (TXT: id, family, pv); a sender connects, both prove they hold the
// secret the Mac issued for the pair, and every frame after that is encrypted (AES-256-GCM, `FrameSealer`).
// Network.framework with peer-to-peer allowed, so two iPhones or iPads find each other over AWDL without a router.

private func peerParameters() -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = 6
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 5
    let params = NWParameters(tls: nil, tcp: tcp)
    params.includePeerToPeer = true
    return params
}

/// One authenticated, encrypted link to another paired device. Frames arrive and callbacks run on its own queue.
final class PeerSession: @unchecked Sendable {
    enum Side {
        /// We connect, to this device.
        case initiator(PeerCredential)
        /// We were connected to; the credential for the id in the hello, or nil to refuse it.
        case responder(@Sendable (String) -> PeerCredential?)
    }

    struct LinkError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "mirrorhowl.peer-link")
    private let side: Side
    private let me: (id: String, name: String)
    private let myNonce = PeerHandshake.makeNonce()
    private var parser = FrameParser()
    private var sealer: FrameSealer?
    private var opener: FrameOpener?
    private var finished = false
    private var lastHeard = Date()
    private var timer: DispatchSourceTimer?

    /// The other device, once it proved who it is.
    private(set) var peer: PeerCredential?
    /// The other end's host, for the listener's rate limit.
    var remoteHost: String { NetworkAddresses.hostString(connection.currentPath?.remoteEndpoint ?? connection.endpoint) ?? "?" }

    var onReady: (@Sendable (PeerSession) -> Void)?
    var onFrame: (@Sendable (PeerSession, Frame) -> Void)?
    /// Called once. `authenticated` is false when the handshake never finished (for the rate limit).
    var onClose: (@Sendable (PeerSession, _ authenticated: Bool, _ reason: String?) -> Void)?

    init(connection: NWConnection, side: Side, me: (id: String, name: String)) {
        self.connection = connection
        self.side = side
        self.me = me
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if case .initiator = self.side {
                    self.sendPlain(.json(.peerHello, PeerHello(deviceId: self.me.id, deviceName: self.me.name, nonce: self.myNonce.base64EncodedString())))
                }
            case .failed(let e): self.finish("Could not reach the device: \(e.localizedDescription)")
            case .cancelled: self.finish(nil)
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
        // The handshake must finish in 5 s; a link that hears nothing for 60 s is closed.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        let started = Date()
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if self.sealer == nil, Date().timeIntervalSince(started) > PeerHandshake.timeout { self.finish("The other device did not answer.") }
            else if Date().timeIntervalSince(self.lastHeard) > 60 { self.finish("The link went quiet.") }
        }
        t.resume()
        timer = t
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self, !self.finished else { return }
            if let data, !data.isEmpty {
                self.lastHeard = Date()
                do {
                    for frame in try self.parser.append(data) {
                        try self.handle(frame)
                        if self.finished { return }
                    }
                } catch {
                    self.finish((error as? LinkError)?.message ?? "The other device sent something that could not be read.")
                    return
                }
            }
            if isComplete || error != nil { self.finish(self.sealer == nil ? "The other device closed the link." : nil); return }
            self.receive()
        }
    }

    private func handle(_ frame: Frame) throws {
        if var opener {
            let inner = try opener.open(frame)
            self.opener = opener
            switch inner.type {
            case .ping: send(Frame(type: .pong, payload: inner.payload))
            case .goodbye: finish(nil)
            default: onFrame?(self, inner)
            }
            return
        }
        switch (side, frame.type) {
        case (.responder(let lookup), .peerHello):
            guard peer == nil, let hello = try? frame.decodeJSON(PeerHello.self), hello.protocolVersion == MirrorProtocol.version,
                  let theirNonce = Data(base64Encoded: hello.nonce), theirNonce.count == PeerHandshake.nonceSize else {
                throw LinkError(message: "Bad hello.")
            }
            guard let credential = lookup(hello.deviceId), let secret = credential.secretData else {
                sendPlain(.json(.peerHelloReply, PeerHelloReply(ok: false, error: "This device does not know yours. Connect both to the Mac once.")))
                throw LinkError(message: "Unknown device \(hello.deviceId).")
            }
            peer = credential
            initiatorNonce = theirNonce
            let proof = PeerHandshake.replyProof(secret: secret, initiator: hello.deviceId, responder: me.id, initiatorNonce: theirNonce, responderNonce: myNonce)
            sendPlain(.json(.peerHelloReply, PeerHelloReply(ok: true, deviceId: me.id, deviceName: me.name, nonce: myNonce.base64EncodedString(),
                                                           proof: proof.base64EncodedString())))
        case (.responder, .peerAuth):
            guard let credential = peer, let secret = credential.secretData, let ni = initiatorNonce,
                  let auth = try? frame.decodeJSON(PeerAuth.self) else { throw LinkError(message: "Bad auth.") }
            let expectedProof = PeerHandshake.authProof(secret: secret, initiator: credential.id, responder: me.id, initiatorNonce: ni, responderNonce: myNonce)
            guard PeerHandshake.matches(Data(base64Encoded: auth.proof), expectedProof) else { throw LinkError(message: "Wrong proof.") }
            let keys = PeerHandshake.sessionKeys(secret: secret, initiator: credential.id, responder: me.id, initiatorNonce: ni, responderNonce: myNonce)
            sealer = FrameSealer(key: keys.responderToInitiator)
            opener = FrameOpener(key: keys.initiatorToResponder)
            onReady?(self)
        case (.initiator(let credential), .peerHelloReply):
            guard let reply = try? frame.decodeJSON(PeerHelloReply.self) else { throw LinkError(message: "Bad answer.") }
            guard reply.ok else { throw LinkError(message: reply.error ?? "\(credential.name) refused the link.") }
            guard reply.deviceId == credential.id, let secret = credential.secretData,
                  let nr = reply.nonce.flatMap({ Data(base64Encoded: $0) }), nr.count == PeerHandshake.nonceSize else {
                throw LinkError(message: "Another device answered.")
            }
            let expectedProof = PeerHandshake.replyProof(secret: secret, initiator: me.id, responder: credential.id, initiatorNonce: myNonce, responderNonce: nr)
            guard PeerHandshake.matches(reply.proof.flatMap { Data(base64Encoded: $0) }, expectedProof) else {
                throw LinkError(message: "\(credential.name) could not prove who it is. Connect both devices to the Mac once.")
            }
            let auth = PeerHandshake.authProof(secret: secret, initiator: me.id, responder: credential.id, initiatorNonce: myNonce, responderNonce: nr)
            sendPlain(.json(.peerAuth, PeerAuth(proof: auth.base64EncodedString())))
            let keys = PeerHandshake.sessionKeys(secret: secret, initiator: me.id, responder: credential.id, initiatorNonce: myNonce, responderNonce: nr)
            sealer = FrameSealer(key: keys.initiatorToResponder)
            opener = FrameOpener(key: keys.responderToInitiator)
            peer = credential
            onReady?(self)
        default:
            throw LinkError(message: "Unexpected \(frame.type) before the link was trusted.")
        }
    }

    private var initiatorNonce: Data?

    private func sendPlain(_ frame: Frame) {
        connection.send(content: frame.encoded(), completion: .contentProcessed { _ in })
    }

    /// Encrypts and sends (on the queue, so frames are sealed in the order they go out).
    func send(_ frame: Frame, completion: (@Sendable (Error?) -> Void)? = nil) {
        queue.async {
            guard !self.finished, var sealer = self.sealer, let sealed = try? sealer.seal(frame) else {
                completion?(LinkError(message: "The link to the other device ended.")); return
            }
            self.sealer = sealer
            self.connection.send(content: sealed.encoded(), completion: .contentProcessed { error in completion?(error) })
        }
    }

    /// Sends and waits until the network took it (back pressure for file chunks).
    func sendAsync(_ frame: Frame) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            send(frame) { error in if let error { cont.resume(throwing: error) } else { cont.resume() } }
        }
    }

    func close() {
        send(.json(.goodbye, Goodbye(reason: "Done."))) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.finish(nil) }
        }
    }

    private func finish(_ reason: String?) {
        if finished { return }
        finished = true
        timer?.cancel()
        timer = nil
        connection.cancel()
        onClose?(self, sealer != nil, reason)
        onClose = nil
        onFrame = nil
        onReady = nil
    }

    /// Connects to `endpoint` and waits until both sides proved who they are.
    static func connect(to endpoint: NWEndpoint, credential: PeerCredential, me: (id: String, name: String),
                        onFrame: @escaping @Sendable (PeerSession, Frame) -> Void,
                        onClose: @escaping @Sendable (String?) -> Void) async throws -> PeerSession {
        let session = PeerSession(connection: NWConnection(to: endpoint, using: peerParameters()), side: .initiator(credential), me: me)
        let once = OnceFlag()
        return try await withCheckedThrowingContinuation { cont in
            session.onFrame = onFrame
            session.onReady = { s in if once.claim() { cont.resume(returning: s) } }
            session.onClose = { _, _, reason in
                if once.claim() { cont.resume(throwing: LinkError(message: reason ?? "Could not reach \(credential.name).")) }
                else { onClose(reason) }
            }
            session.start()
        }
    }
}

/// True for the first caller only.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.withLock { defer { done = true }; return !done } }
}

/// Finds paired devices that advertise `_mirrorhowl-peer._tcp`, by the id in their TXT record.
final class PeerBrowser: @unchecked Sendable {
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "mirrorhowl.peer-browser")
    /// Device id → where to connect. Called on the browser's queue.
    var onChange: (@Sendable ([String: NWEndpoint]) -> Void)?

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: MirrorProtocol.peerBonjourType, domain: nil), using: peerParameters())
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var found: [String: NWEndpoint] = [:]
            for r in results {
                guard case .bonjour(let txt) = r.metadata, let id = txt["id"], txt["pv"] == String(MirrorProtocol.version) else { continue }
                found[id] = r.endpoint
            }
            self?.onChange?(found)
        }
        b.start(queue: queue)
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
        onChange?([:])
    }
}

/// Takes files from other paired devices while the app is open: advertises, checks each link, saves into `directory`.
final class PeerListener: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "mirrorhowl.peer-listener")
    private var limiter = PeerRateLimiter()
    private var sessions: [ObjectIdentifier: PeerSession] = [:]
    private let me: (id: String, name: String, family: DeviceFamily)
    private let credentials: @Sendable () -> [PeerCredential]
    private let directory: URL
    /// A file event from a device (on a link's queue).
    var onEvent: (@Sendable (FileReceiver.Event, PeerCredential) -> Void)?
    /// A link or text from a device; returns why it was refused, or nil. Called on the main actor.
    var onItem: (@MainActor @Sendable (ShareItem, PeerCredential) -> String?)?

    init(me: (id: String, name: String, family: DeviceFamily), directory: URL, credentials: @escaping @Sendable () -> [PeerCredential]) {
        self.me = me
        self.directory = directory
        self.credentials = credentials
    }

    var isRunning: Bool { queue.sync { listener != nil } }

    func start() {
        queue.async { [weak self] in
            // The same port each time when it is free, so a device that found this one before reaches it again.
            guard let self, self.listener == nil,
                  let l = (try? NWListener(using: peerParameters(), on: NWEndpoint.Port(rawValue: MirrorProtocol.defaultPeerPort)!))
                    ?? (try? NWListener(using: peerParameters())) else { return }
            var txt = NWTXTRecord()
            txt["id"] = self.me.id
            txt["family"] = self.me.family.rawValue
            txt["pv"] = String(MirrorProtocol.version)
            l.service = NWListener.Service(name: self.me.name, type: MirrorProtocol.peerBonjourType, txtRecord: txt)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { state in
                if case .failed(let e) = state { networkLog.error("peer listener: \(e.localizedDescription, privacy: .public)") }
            }
            l.start(queue: self.queue)
            self.listener = l
            networkLog.info("taking files from paired devices directly")
        }
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            for s in self.sessions.values { s.close() }
        }
    }

    private func accept(_ c: NWConnection) {
        let host = NetworkAddresses.hostString(c.endpoint) ?? "?"
        guard limiter.allow(host: host, active: sessions.count) else {
            networkLog.info("peer link from \(host, privacy: .public) refused (rate limit)")
            c.cancel()
            return
        }
        let credentials = self.credentials
        let session = PeerSession(connection: c, side: .responder({ id in credentials().first { $0.id == id } }), me: (me.id, me.name))
        let receiver = FileInbox(directory: directory)
        session.onFrame = { [weak self] s, frame in
            guard frame.channel == .file, let peer = s.peer else { return }
            if frame.type == .shareItem, let item = try? frame.decodeJSON(ShareItem.self) {
                let handler = self?.onItem
                Task { @MainActor in
                    let error: String? = handler.map { $0(item, peer) } ?? "Not taken."
                    s.send(.json(.fileAck, FileAck(transferId: item.itemId, ok: error == nil, error: error), channel: .file))
                }
                return
            }
            guard let event = receiver.receiver.handle(frame) else { return }
            switch event {
            case .finished(_, _, let ack): s.send(.json(.fileAck, ack, channel: .file))
            case .failed(_, _, _, let ack?): s.send(.json(.fileAck, ack, channel: .file))
            default: break
            }
            self?.onEvent?(event, peer)
        }
        session.onClose = { [weak self] s, authenticated, reason in
            receiver.receiver.cancelAll()
            guard let self else { return }
            self.queue.async {
                self.sessions[ObjectIdentifier(s)] = nil
                if !authenticated {
                    self.limiter.failed(host: host)
                    networkLog.info("peer link from \(host, privacy: .public) failed: \(reason ?? "closed", privacy: .public)")
                }
            }
        }
        sessions[ObjectIdentifier(session)] = session
        session.start()
    }
}

/// Receives files on one queue (where its frames arrive). Only used from that queue.
final class FileInbox: @unchecked Sendable {
    let receiver: FileReceiver
    init(directory: URL) { receiver = FileReceiver(directory: directory) }
}
