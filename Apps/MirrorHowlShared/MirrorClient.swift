import CryptoKit
import Foundation
import Network
import os
import MirrorHowlKit

/// Connection log: Console, subsystem MirrorHowl, category network.
let networkLog = Logger(subsystem: "MirrorHowl", category: "network")

/// One TCP connection from the iPad to the Mac. The app and the broadcast extension each open their own.
///
/// Path: with the Connection setting on Direct (default) the first try is peer-to-peer Wi-Fi only (AWDL, like
/// iPhone Mirroring): the Wi-Fi network's interfaces are prohibited, so iOS cannot pick the router. If that is not
/// ready in 3 s, it connects normally and tries peer-to-peer again every 60 s in the background; when that works the
/// stream moves to the new connection without stopping (the Mac keeps the picture).
///
/// Flow: connect, send `hello` (or `pairRequest` when pairing), wait for `authResult` / `pairResult`,
/// then stream frames. Video frames are dropped (not queued) when the network falls behind.
///
/// Thread safety: network work runs on a private serial queue. State, counters and callbacks are guarded by
/// a lock, so they can be read and replaced from any thread (the app swaps callbacks from the main actor
/// while the queue may be calling them). Callbacks are called on the private queue.
final class MirrorClient: @unchecked Sendable {
    enum State: Equatable, Sendable {
        case idle, connecting, ready, failed(FriendlyError.Kind), closed
    }

    enum Opening: Sendable {
        case hello(Hello)
        case pair(PairRequest)
        /// Pairing by approval: the Mac answers `pairChallenge`, then `pairResult` once its user allowed it.
        case approval(PairApprovalRequest)
    }

    struct ClientError: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let queue = DispatchQueue(label: "mirrorhowl.client")
    private let lock = NSLock()
    private let opening: Opening

    /// How one connection attempt may route.
    enum Route: String, Sendable {
        /// Peer-to-peer only (the Wi-Fi network's interfaces prohibited).
        case direct
        /// Whatever iOS picks, peer-to-peer allowed.
        case any
        /// The Wi-Fi network only.
        case router
    }

    private struct Attempt {
        let endpoint: NWEndpoint
        let route: Route
    }

    // Only touched on `queue`.
    private var connection: NWConnection?
    private var parser = FrameParser()
    private var attempts: [Attempt] = []
    private var currentAttempt: Attempt?
    private var authenticated = false
    /// An attempt was blocked by the Local Network privacy setting (not merely unanswered).
    private var localNetworkDenied = false
    private var timeout: DispatchWorkItem?
    /// The Bonjour endpoint of the Mac (peer-to-peer needs it: an IP address resolves only on the router's network).
    private var serviceEndpoint: NWEndpoint?
    private var mode: ConnectionMode
    private var onDirect = false
    private var upgradeTimer: DispatchSourceTimer?
    // A second connection on another path, swapped in once the Mac accepted it.
    private var probe: NWConnection?
    private var probeRoute: Route = .direct
    private var probeParser = FrameParser()
    private var probeBuffered: [Frame] = []
    // Peer-to-peer discovery while a direct try runs (see `browsePeerToPeer`).
    private var p2pBrowser: NWBrowser?
    private var p2pFound: (() -> Void)?
    private var lookingForPeerToPeer = false
    private let interfaces = InterfaceWatcher.shared
    // UDP video (the real-time path), offered by the Mac after the hello.
    private var udp: NWConnection?
    private var udpKey: SymmetricKey?
    private var udpSessionId: UInt32 = 0
    private var packetizers: [UInt8: UDPPacketizer] = [:]
    private var udpTimer: DispatchSourceTimer?
    private var udpStartedAt = Date.distantPast
    private var lastFeedback = Date.distantPast
    private var sentSinceFeedback = 0
    private var silentFeedbacks = 0
    /// The token from a pairing answer (a pairing connection has none before).
    private var learnedToken: String?
    // Liveness: the Mac pings every 2 s, so a trusted connection that hears nothing for `silenceLimit` is dead (the
    // Mac quit or restarted without its goodbye reaching this device, or the peer-to-peer link went away). TCP alone
    // takes minutes to notice.
    private var liveness = Liveness()
    private var watchdog: DispatchSourceTimer?

    // Guarded by `lock`.
    private var _state: State = .idle
    private var _pendingBytes = 0
    private var _onStateChange: (@Sendable (State) -> Void)?
    private var _onPairResult: (@Sendable (PairResult, NWEndpoint?) -> Void)?
    private var _onFrame: (@Sendable (Frame) -> Void)?
    private var _pathLabel = "Not connected"
    private var _lastBulkSend = Date.distantPast
    private var _udpActive = false

    /// Most bytes waiting to be sent before video frames are dropped.
    let maxPendingBytes = 3 * 1024 * 1024
    /// Most bytes waiting before a run of sound is dropped: about a third of a second of 44.1 kHz stereo. More would
    /// be sound that plays late on the Mac (it is played live, not only recorded).
    let maxPendingAudioBytes = 64 * 1024

    var onStateChange: (@Sendable (State) -> Void)? {
        get { lock.withLock { _onStateChange } }
        set { lock.withLock { _onStateChange = newValue } }
    }
    /// Called with `pairResult` when pairing.
    var onPairResult: (@Sendable (PairResult, NWEndpoint?) -> Void)? {
        get { lock.withLock { _onPairResult } }
        set { lock.withLock { _onPairResult = newValue } }
    }
    /// Called for other frames from the Mac.
    var onFrame: (@Sendable (Frame) -> Void)? {
        get { lock.withLock { _onFrame } }
        set { lock.withLock { _onFrame = newValue } }
    }

    var state: State { lock.withLock { _state } }
    /// What the Mac listed in `authResult.features` (links and text need `MirrorProtocol.featureItems`).
    var macFeatures: [String] { lock.withLock { _macFeatures } }
    private var _macFeatures: [String] = []
    var isReady: Bool { state == .ready }
    /// "Direct (peer-to-peer)" or "Wi-Fi router".
    var pathLabel: String { lock.withLock { _pathLabel } }
    /// How video goes out: "UDP" or "TCP".
    var transportLabel: String { lock.withLock { _udpActive } ? "UDP" : "TCP" }

    init(opening: Opening, mode: ConnectionMode = SharedSettings().connectionMode) {
        self.opening = opening
        self.mode = mode
        interfaces.start()
    }

    private func setState(_ new: State) {
        let callback: (@Sendable (State) -> Void)? = lock.withLock {
            guard _state != new else { return nil }
            _state = new
            return _onStateChange
        }
        networkLog.info("client state: \(String(describing: new), privacy: .public)")
        callback?(new)
    }

    func connect(to endpoints: [NWEndpoint]) {
        // The interface list arrives a moment after the watcher starts; the direct try needs it.
        let wait: Double = interfaces.hasUpdate ? 0 : 0.3
        queue.asyncAfter(deadline: .now() + wait) {
            self.serviceEndpoint = endpoints.first { if case .service = $0 { return true }; return false }
            self.attempts = Self.plan(endpoints, mode: self.mode)
            self.localNetworkDenied = false
            self.tryNext()
        }
    }

    /// Direct: peer-to-peer only to the Bonjour service first, then the normal tries. Router: the Wi-Fi network only.
    private static func plan(_ endpoints: [NWEndpoint], mode: ConnectionMode) -> [Attempt] {
        switch mode {
        case .router:
            return endpoints.map { Attempt(endpoint: $0, route: .router) }
        case .direct:
            let services = endpoints.filter { if case .service = $0 { return true }; return false }
            return services.map { Attempt(endpoint: $0, route: .direct) } + endpoints.map { Attempt(endpoint: $0, route: .any) }
        }
    }

    /// TCP with no Nagle (every frame goes out at once), keepalive, interactive video service class.
    private func parameters(_ route: Route) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = route == .direct ? 3 : 6
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.serviceClass = .interactiveVideo
        switch route {
        case .direct:
            params.includePeerToPeer = true
            // Forbid every interface that is not peer-to-peer, so the connection (and the Bonjour lookup) can only
            // use AWDL. iOS otherwise prefers the router when both are on the same network.
            params.prohibitedInterfaces = interfaces.infrastructure()
            params.prohibitedInterfaceTypes = [.cellular, .wiredEthernet, .loopback]
        case .any:
            params.includePeerToPeer = true
        case .router:
            params.includePeerToPeer = false
        }
        return params
    }

    /// Why every attempt failed: Local Network only when iOS said it blocked one; otherwise the Mac didn't answer
    /// (its app is closed, it is asleep, or it is on another network).
    private var outOfAttempts: FriendlyError.Kind { localNetworkDenied ? .localNetworkBlocked : .macNotFound }

    /// Notes whether iOS's Local Network setting blocked this attempt (a policy-denied error or path).
    private func noteDenied(_ error: NWError?, _ c: NWConnection) {
        guard FriendlyError.isLocalNetworkDenied(error, unsatisfiedReason: c.currentPath?.unsatisfiedReason) else { return }
        if !localNetworkDenied { networkLog.error("Local Network is off for this app (policy denied)") }
        localNetworkDenied = true
    }

    private func tryNext() {
        guard !attempts.isEmpty else {
            stopPeerToPeerBrowse()
            setState(.failed(outOfAttempts))
            return
        }
        let attempt = attempts.removeFirst()
        currentAttempt = attempt
        networkLog.info("connecting to \(String(describing: attempt.endpoint), privacy: .public) (\(attempt.route.rawValue, privacy: .public))")
        // Wakes peer-to-peer discovery so the lookup below can find the Mac over AWDL (see browsePeerToPeer).
        if attempt.route == .direct { browsePeerToPeer(found: {}) } else { stopPeerToPeerBrowse() }
        let c = NWConnection(to: attempt.endpoint, using: parameters(attempt.route))
        connection = c
        parser = FrameParser()
        authenticated = false
        setState(.connecting)
        c.stateUpdateHandler = { [weak self] s in self?.handle(s, connection: c) }
        c.start(queue: queue)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.connection === c, !self.authenticated else { return }
            if attempt.route == .direct { networkLog.info("peer-to-peer not ready in 3 s, trying the Wi-Fi network") }
            c.cancel()
            self.connection = nil
            self.tryNext()
        }
        timeout?.cancel()
        timeout = work
        // Peer-to-peer gets 3 s, then the normal path.
        queue.asyncAfter(deadline: .now() + (attempt.route == .direct ? 3 : 8), execute: work)
    }

    private func handle(_ s: NWConnection.State, connection c: NWConnection) {
        guard connection === c else { return }
        networkLog.info("connection: \(String(describing: s), privacy: .public)")
        switch s {
        case .ready:
            networkLog.info("connected over \(PathKind.describe(c.currentPath), privacy: .public)")
            if currentAttempt?.route == .direct, !PathKind.isDirect(c.currentPath) {
                networkLog.info("the peer-to-peer try used \(PathKind.describe(c.currentPath), privacy: .public); next try")
                timeout?.cancel(); c.cancel(); connection = nil; tryNext(); return
            }
            switch opening {
            case .hello(let h): sendNow(.json(.hello, h), completion: nil)
            case .pair(let p): sendNow(.json(.pairRequest, p), completion: nil)
            case .approval(let r): sendNow(.json(.pairApprovalRequest, r), completion: nil)
            }
            receive(c)
        case .failed, .cancelled:
            if case .failed(let error) = s, !authenticated { noteDenied(error, c) }
            if !authenticated {
                timeout?.cancel()
                connection = nil
                if case .failed = s { tryNext() }
            } else {
                connection = nil
                upgradeTimer?.cancel(); upgradeTimer = nil
                stopWatchdog()
                dropProbe()
                stopUDP()
                setState(.closed)
            }
        case .waiting(let error):
            // No answer (no Bonjour service, connection refused) or Local Network denied: don't wait forever. Only
            // a policy-denied error or path counts as Local Network; anything else means the Mac isn't there.
            networkLog.error("connection waiting: \(error.localizedDescription, privacy: .public)")
            if !authenticated {
                noteDenied(error, c)
                _ = FriendlyError.classify(error, context: "connection waiting") // logs the details
                timeout?.cancel(); c.cancel(); connection = nil
                tryNext()
            }
        default:
            break
        }
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, self.connection === c else { return }
            if let data, !data.isEmpty {
                self.heard()
                do {
                    // Once trusted, messages from a newer Mac are skipped rather than ending the connection.
                    self.parser.skipsUnknown = self.authenticated
                    for frame in try self.parser.append(data) { self.handle(frame, connection: c) }
                } catch {
                    networkLog.error("bad data from the Mac: \(error.localizedDescription, privacy: .public)")
                    self.setState(.failed(.versionMismatch))
                    c.cancel()
                    return
                }
            }
            if isComplete || error != nil {
                c.cancel()
                if self.authenticated { self.connection = nil; self.stopWatchdog(); self.setState(.closed) }
                return
            }
            self.receive(c)
        }
    }

    private func handle(_ frame: Frame, connection c: NWConnection) {
        switch frame.type {
        case .authResult:
            timeout?.cancel()
            let result = try? frame.decodeJSON(AuthResult.self)
            if result?.ok == true {
                lock.withLock { _macFeatures = result?.features ?? [] }
                authenticated = true
                connected(c)
                setState(.ready)
                if let m = result?.connection { modeChanged(m) }
            } else {
                networkLog.error("hello refused: \(result?.error ?? "no reason", privacy: .public)")
                let kind = FriendlyError.kind(fromText: result?.error ?? "")
                setState(.failed(kind == .unknown ? .notPaired : kind))
                c.cancel()
            }
        case .pairChallenge:
            // The Mac is asking its user (up to a minute): no connect timeout while waiting.
            timeout?.cancel()
            onFrame?(frame)
        case .pairResult:
            networkLog.info("pairResult received")
            timeout?.cancel()
            let result = (try? frame.decodeJSON(PairResult.self)) ?? PairResult(ok: false, error: "Bad answer from the Mac.")
            learnedToken = result.token
            // Report the result before the state change, so the app can store the token first.
            onPairResult?(result, c.currentPath?.remoteEndpoint)
            if result.ok {
                authenticated = true
                connected(c)
                setState(.ready)
            } else {
                networkLog.error("pairing refused: \(result.error ?? "no reason", privacy: .public)")
                let kind = FriendlyError.kind(fromText: result.error ?? "")
                setState(.failed(kind == .unknown ? .wrongCode : kind))
                c.cancel()
            }
        case .ping:
            // Echo plus this device's clock, so the Mac can measure glass-to-glass latency.
            sendNow(Frame(type: .pong, channel: .control, payload: PingPayload.pong(echo: frame.payload)), completion: nil)
        case .udpOffer:
            if let offer = try? frame.decodeJSON(UDPOffer.self) { startUDP(offer) }
        case .udpReady:
            udpReady()
        case .videoFeedback:
            if let fb = try? frame.decodeJSON(VideoFeedback.self) { feedback(fb) }
            onFrame?(frame)
        case .connectionMode:
            if let pref = try? frame.decodeJSON(ConnectionPreference.self) { modeChanged(pref.mode) }
        case .goodbye:
            let reason = (try? frame.decodeJSON(Goodbye.self))?.reason ?? "The Mac closed the connection."
            networkLog.info("goodbye from the Mac: \(reason, privacy: .public)")
            let kind = FriendlyError.kind(fromText: reason)
            setState(.failed(kind == .unknown ? .macNotFound : kind))
            c.cancel()
        default:
            onFrame?(frame)
        }
    }

    /// Sends a control frame (always queued).
    func send(_ frame: Frame) { queue.async { self.sendNow(frame, completion: nil) } }

    /// Sends a video frame unless the network is behind. Returns false when dropped, so the caller can ask
    /// the encoder for a keyframe. Never blocks.
    @discardableResult
    func sendVideo(_ frame: Frame, isKeyframe: Bool) -> Bool {
        // Over UDP: never queued, never blocks; losses come back as feedback and keyframe requests.
        if lock.withLock({ _state == .ready && _udpActive }) {
            queue.async { self.sendUDP(frame, keyframe: isKeyframe) }
            return true
        }
        let ok = lock.withLock { () -> Bool in
            guard _state == .ready else { return false }
            if _pendingBytes > maxPendingBytes && !isKeyframe { return false }
            return _pendingBytes <= maxPendingBytes * 2
        }
        if ok { send(frame) }
        return ok
    }

    /// Sends a run of sound (`audioFrame`) over TCP, which is small and must arrive in order. Dropped (false) when the
    /// network is behind, like a video frame: a gap of silence is better than sound that lags.
    @discardableResult
    func sendAudio(_ frame: Frame) -> Bool {
        let ok = lock.withLock { _state == .ready && _pendingBytes <= maxPendingAudioBytes }
        if ok { send(frame) }
        return ok
    }

    /// Sends a video config: always over TCP (reliable), and over UDP too when video goes there, so it arrives in order
    /// with the keyframe after it.
    func sendConfig(_ frame: Frame) {
        let viaUDP = lock.withLock { _udpActive }
        queue.async {
            self.sendNow(frame, completion: nil)
            if viaUDP { self.sendUDP(frame, keyframe: true) }
        }
    }

    /// Sends a frame and waits until the network stack took it (back pressure for file chunks).
    func sendAsync(_ frame: Frame) async throws {
        lock.withLock { _lastBulkSend = Date() } // no path switch in the middle of a file
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.connection != nil, self.isReady else {
                    cont.resume(throwing: ClientError(message: "Not connected to the Mac."))
                    return
                }
                // The completion runs exactly once, also when the connection is cancelled.
                self.sendNow(frame) { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            }
        }
    }

    private func sendNow(_ frame: Frame, completion: (@Sendable (Error?) -> Void)?) {
        guard let c = connection else { completion?(ClientError(message: "Not connected to the Mac.")); return }
        let data = frame.encoded()
        let count = data.count
        lock.withLock { _pendingBytes += count }
        c.send(content: data, completion: .contentProcessed { [weak self] error in
            self?.lock.withLock { self?._pendingBytes -= count }
            completion?(error)
        })
    }

    func close(reason: String = "Stopped on the device.") {
        queue.async {
            self.timeout?.cancel()
            self.attempts = []
            self.upgradeTimer?.cancel(); self.upgradeTimer = nil
            self.stopWatchdog()
            self.dropProbe()
            self.stopPeerToPeerBrowse()
            self.stopUDP()
            guard let c = self.connection else { self.setState(.closed); return }
            if self.isReady {
                let data = Frame.json(.goodbye, Goodbye(reason: reason)).encoded()
                c.send(content: data, completion: .contentProcessed { _ in c.cancel() })
            } else {
                c.cancel()
            }
            self.connection = nil
            self.setState(.closed)
        }
    }

    // MARK: Path (peer-to-peer or the router)

    /// Called on the queue once the Mac accepted a connection.
    private func connected(_ c: NWConnection) {
        if probe == nil, !lookingForPeerToPeer { stopPeerToPeerBrowse() }
        onDirect = PathKind.isDirect(c.currentPath)
        let label = PathKind.friendly(PathKind.describe(c.currentPath))
        lock.withLock { _pathLabel = label }
        networkLog.info("using \(label, privacy: .public): \(PathKind.describe(c.currentPath), privacy: .public), setting \(self.mode.rawValue, privacy: .public)")
        updateUpgradeTimer()
        startWatchdog()
    }

    // MARK: Liveness

    /// Called on the queue for every byte that arrives on the current connection.
    private func heard() { liveness.heard() }

    private func startWatchdog() {
        liveness = Liveness()
        guard watchdog == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.watchdogTick() }
        t.resume()
        watchdog = t
    }

    private func stopWatchdog() {
        watchdog?.cancel(); watchdog = nil
    }

    private func watchdogTick() {
        let dead = liveness.tick()
        guard dead, authenticated, let c = connection else { return }
        networkLog.error("nothing from the Mac for \(self.liveness.silence()) s: the connection is dead")
        connection = nil
        c.stateUpdateHandler = nil
        c.cancel()
        upgradeTimer?.cancel(); upgradeTimer = nil
        stopWatchdog()
        dropProbe()
        stopUDP()
        setState(.closed)
    }

    /// Checks now that the Mac still answers (its Bonjour service just came back, so it may have restarted): a ping,
    /// and the connection is closed if nothing arrives within 2.5 s.
    func checkAlive() {
        queue.async {
            guard self.authenticated, self.connection != nil, self.watchdog != nil, self.liveness.startCheck() else { return }
            networkLog.info("checking that the Mac still answers")
            self.sendNow(Frame(type: .ping, channel: .control, payload: PingPayload.ping()), completion: nil)
        }
    }

    /// The Mac's Connection setting (at connect, or changed in its Settings). Moves now if the path does not match.
    private func modeChanged(_ new: ConnectionMode) {
        SharedSettings().connectionMode = new
        let changed = new != mode
        mode = new
        guard authenticated else { return }
        if changed { networkLog.info("connection setting is now \(new.rawValue, privacy: .public)") }
        updateUpgradeTimer()
        if new == .direct, !onDirect, changed { startProbe(.direct) }
        if new == .router, onDirect { startProbe(.router) }
    }

    /// On the router with Direct chosen: try peer-to-peer again every 60 s.
    private func updateUpgradeTimer() {
        let want = mode == .direct && !onDirect && authenticated && serviceEndpoint != nil
        if !want { upgradeTimer?.cancel(); upgradeTimer = nil; return }
        guard upgradeTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 60, repeating: 60)
        t.setEventHandler { [weak self] in self?.startProbe(.direct) }
        t.resume()
        upgradeTimer = t
    }

    /// Opens a second connection on `route` and sends the same hello. The Mac attaches it as the newer connection;
    /// then this client moves to it and closes the old one. Nothing stops on screen.
    ///
    /// For the direct path it first browses peer-to-peer until the Mac shows up there (at most `peerToPeerLookup`
    /// seconds): without that, iOS answers the lookup from the router's address only and the try never reaches AWDL.
    private func startProbe(_ route: Route) {
        guard probe == nil, !lookingForPeerToPeer, authenticated, connection != nil, case .hello = opening, serviceEndpoint != nil else { return }
        if lock.withLock({ Date().timeIntervalSince(_lastBulkSend) < 5 }) { return } // a file is being sent
        guard route == .direct else { openProbe(route); return }
        networkLog.info("looking for the Mac over peer-to-peer")
        lookingForPeerToPeer = true
        let started = Date()
        browsePeerToPeer { [weak self] in
            guard let self, self.lookingForPeerToPeer else { return }
            self.lookingForPeerToPeer = false
            networkLog.info("the Mac is visible over peer-to-peer after \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            self.openProbe(.direct)
        }
        queue.asyncAfter(deadline: .now() + Self.peerToPeerLookup) { [weak self] in
            guard let self, self.lookingForPeerToPeer else { return }
            self.lookingForPeerToPeer = false
            networkLog.info("the Mac is not visible over peer-to-peer within \(Int(Self.peerToPeerLookup)) s; staying on the router")
            self.stopPeerToPeerBrowse()
        }
    }

    /// How long a background direct try looks for the Mac over peer-to-peer.
    static let peerToPeerLookup: TimeInterval = 6

    private func openProbe(_ route: Route) {
        guard probe == nil, authenticated, connection != nil, case .hello(let hello) = opening, let endpoint = serviceEndpoint else {
            stopPeerToPeerBrowse(); return
        }
        networkLog.info("trying \(route.rawValue, privacy: .public) path in the background")
        let c = NWConnection(to: endpoint, using: parameters(route))
        probe = c
        probeRoute = route
        probeParser = FrameParser()
        probeBuffered = []
        c.stateUpdateHandler = { [weak self] s in
            guard let self, self.probe === c else { return }
            switch s {
            case .ready:
                let direct = PathKind.isDirect(c.currentPath)
                guard direct == (route == .direct) else {
                    networkLog.info("background try landed on \(PathKind.describe(c.currentPath), privacy: .public); staying")
                    self.dropProbe(); return
                }
                c.send(content: Frame.json(.hello, hello).encoded(), completion: .contentProcessed { _ in })
                self.probeReceive(c)
            case .failed, .cancelled, .waiting:
                self.dropProbe()
            default: break
            }
        }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + (route == .direct ? 3 : 8)) { [weak self] in
            guard let self, self.probe === c else { return }
            networkLog.info("background \(route.rawValue, privacy: .public) try not ready in time")
            self.dropProbe()
        }
    }

    private func probeReceive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, self.probe === c else { return }
            var frames: [Frame] = []
            if let data, !data.isEmpty { frames = (try? self.probeParser.append(data)) ?? [] }
            for (i, frame) in frames.enumerated() {
                switch frame.type {
                case .authResult:
                    let result = try? frame.decodeJSON(AuthResult.self)
                    guard result?.ok == true else { self.dropProbe(); return }
                    self.swap(to: c, after: Array(frames[(i + 1)...]))
                    return
                case .ping:
                    c.send(content: Frame(type: .pong, channel: .control, payload: PingPayload.pong(echo: frame.payload)).encoded(),
                           completion: .contentProcessed { _ in })
                default:
                    self.probeBuffered.append(frame)
                }
            }
            if isComplete || error != nil { self.dropProbe(); return }
            self.probeReceive(c)
        }
    }

    /// Moves to the new connection: frames go out on it from now on, the old one closes a moment later (bytes in flight
    /// still arrive; the Mac already treats the new one as current).
    private func swap(to c: NWConnection, after rest: [Frame]) {
        let old = connection
        stopUDP() // the new connection gets its own UDP offer
        connection = c
        parser = probeParser
        probe = nil
        stopPeerToPeerBrowse()
        connected(c)
        networkLog.info("moved the connection to \(PathKind.describe(c.currentPath), privacy: .public)")
        for frame in probeBuffered + rest { handle(frame, connection: c) }
        probeBuffered = []
        receive(c)
        queue.asyncAfter(deadline: .now() + 1) { old?.cancel() }
    }

    private func dropProbe() {
        probe?.stateUpdateHandler = nil
        probe?.cancel()
        probe = nil
        probeBuffered = []
        lookingForPeerToPeer = false
        stopPeerToPeerBrowse()
    }

    /// Browses for the Mac's service over peer-to-peer only. iOS looks a Bonjour name up over AWDL only while this
    /// process browses or listens peer-to-peer; otherwise it answers from the router's address alone and a direct try
    /// stalls. The device app browses while it is in front, but the broadcast extension and the app in the background
    /// do not, so after the Mac relaunched every direct try failed and the device stayed on the router (seen for 15
    /// minutes). `found` runs once, on the queue, when the Mac's service shows up on a peer-to-peer interface.
    private func browsePeerToPeer(found: @escaping () -> Void) {
        stopPeerToPeerBrowse()
        guard case .service(let name, let type, let domain, _)? = serviceEndpoint else { return }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        params.prohibitedInterfaces = interfaces.infrastructure()
        params.prohibitedInterfaceTypes = [.cellular, .wiredEthernet, .loopback]
        let b = NWBrowser(for: .bonjour(type: type, domain: domain), using: params)
        p2pFound = found
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.p2pBrowser === b else { return }
            let seen = results.contains { r in
                guard case .service(let n, _, _, _) = r.endpoint, n == name else { return false }
                return r.interfaces.isEmpty || r.interfaces.contains { PathKind.isPeerToPeer(interface: $0.name) }
            }
            guard seen, let call = self.p2pFound else { return }
            self.p2pFound = nil
            call()
        }
        b.stateUpdateHandler = { state in
            if case .failed(let e) = state { networkLog.info("peer-to-peer browse failed: \(e.localizedDescription, privacy: .public)") }
        }
        b.start(queue: queue)
        p2pBrowser = b
    }

    private func stopPeerToPeerBrowse() {
        p2pBrowser?.browseResultsChangedHandler = nil
        p2pBrowser?.cancel()
        p2pBrowser = nil
        p2pFound = nil
    }

    // MARK: UDP video

    private var identity: (token: String, deviceId: String, role: String)? {
        switch opening {
        case .hello(let h): return (h.token, h.deviceId, h.role.rawValue)
        case .pair(let p): return learnedToken.map { ($0, p.deviceId, PeerRole.app.rawValue) }
        case .approval(let r): return learnedToken.map { ($0, r.deviceId, PeerRole.app.rawValue) }
        }
    }

    /// Opens UDP to the Mac on the same interface as the control connection and sends signed probes until the Mac
    /// says they arrive. Not confirmed in 3 s: video stays on TCP.
    private func startUDP(_ offer: UDPOffer) {
        stopUDP()
        guard let c = connection, case .hostPort(let host, _)? = c.currentPath?.remoteEndpoint,
              let port = NWEndpoint.Port(rawValue: offer.port), let salt = Data(base64Encoded: offer.salt), let id = identity else {
            networkLog.info("UDP offer not usable; video stays on TCP")
            return
        }
        udpKey = UDPVideo.key(token: id.token, salt: salt, deviceId: id.deviceId, role: id.role)
        udpSessionId = offer.sessionId
        packetizers = [:]
        let params = NWParameters.udp
        params.serviceClass = .interactiveVideo
        params.includePeerToPeer = true
        if let iface = c.currentPath?.availableInterfaces.first { params.requiredInterface = iface } // same path as TCP
        let u = NWConnection(host: host, port: port, using: params)
        udp = u
        udpStartedAt = Date()
        u.stateUpdateHandler = { [weak self] state in
            guard let self, self.udp === u else { return }
            if case .failed(let e) = state {
                networkLog.info("UDP failed (\(e.localizedDescription, privacy: .public)); video on TCP")
                self.fallBackToTCP()
            }
        }
        u.start(queue: queue)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.05, repeating: 0.2)
        t.setEventHandler { [weak self] in self?.udpTick() }
        t.resume()
        udpTimer = t
        networkLog.info("trying UDP video to port \(offer.port) over \(PathKind.describe(c.currentPath), privacy: .public)")
    }

    /// Every 200 ms: probes until UDP is confirmed; then a check that feedback still comes.
    private func udpTick() {
        guard let u = udp, let key = udpKey else { return }
        let active = lock.withLock { _udpActive }
        if !active {
            if Date().timeIntervalSince(udpStartedAt) > 3 {
                networkLog.info("UDP did not get through in 3 s (blocked?); video stays on TCP")
                stopUDP()
                return
            }
            u.send(content: UDPPacketizer(sessionId: udpSessionId, channel: 0, key: key).probe(), completion: .idempotent)
            return
        }
        // Sending but the Mac reports nothing for 2.5 s: UDP stopped getting through.
        if sentSinceFeedback > 0, Date().timeIntervalSince(lastFeedback) > 2.5 {
            networkLog.info("no UDP feedback for 2.5 s; video back on TCP")
            fallBackToTCP()
        }
    }

    private func udpReady() {
        guard udp != nil else { return }
        let was = lock.withLock { () -> Bool in defer { _udpActive = true }; return _udpActive }
        guard !was else { return }
        lastFeedback = Date()
        sentSinceFeedback = 0
        silentFeedbacks = 0
        networkLog.info("video over UDP")
        askForKeyframes() // a clean start on the new transport
    }

    private func feedback(_ fb: VideoFeedback) {
        guard lock.withLock({ _udpActive }) else { return }
        if fb.received == 0, sentSinceFeedback > 0 {
            silentFeedbacks += 1
            if silentFeedbacks >= 2 { networkLog.info("the Mac gets no UDP video; back on TCP"); fallBackToTCP(); return }
        } else {
            silentFeedbacks = 0
        }
        lastFeedback = Date()
        sentSinceFeedback = 0
    }

    private func sendUDP(_ frame: Frame, keyframe: Bool) {
        guard let u = udp, let key = udpKey, lock.withLock({ _udpActive }) else {
            if frame.type == .videoFrame { sendNow(frame, completion: nil) } // UDP just stopped: TCP
            return
        }
        let channel = frame.channel.rawValue
        var p = packetizers[channel] ?? UDPPacketizer(sessionId: udpSessionId, channel: channel, key: key)
        // Capture time: the first 8 bytes of a video frame's payload.
        let capture = frame.type == .videoFrame ? frame.payload.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } : MonoClock.nowMicros()
        let grams = p.packetize(frame.encoded(), keyframe: keyframe, captureMicros: capture)
        packetizers[channel] = p
        u.batch { for g in grams { u.send(content: g, completion: .idempotent) } }
        sentSinceFeedback += grams.count
    }

    private func fallBackToTCP() {
        let was = lock.withLock { _udpActive }
        stopUDP()
        if was { askForKeyframes() }
    }

    private func stopUDP() {
        udpTimer?.cancel(); udpTimer = nil
        udp?.stateUpdateHandler = nil
        udp?.cancel(); udp = nil
        udpKey = nil
        packetizers = [:]
        lock.withLock { _udpActive = false }
    }

    /// The encoders send config and a keyframe again (same as the Mac asking).
    private func askForKeyframes() {
        for ch in [Channel.screen, .camera] { onFrame?(Frame(type: .requestKeyframe, channel: ch)) }
    }
}

/// The current network interfaces that are not peer-to-peer (en0 and so on), to prohibit them for a direct try.
final class InterfaceWatcher: @unchecked Sendable {
    static let shared = InterfaceWatcher()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var others: [NWInterface] = []
    private var started = false
    private var updated = false
    var hasUpdate: Bool { lock.withLock { updated } }

    func start() {
        let first = lock.withLock { () -> Bool in defer { started = true }; return !started }
        guard first else { return }
        monitor.pathUpdateHandler = { [weak self] path in
            let list = path.availableInterfaces.filter { !PathKind.isPeerToPeer(interface: $0.name) }
            self?.lock.withLock { self?.others = list; self?.updated = true }
        }
        monitor.start(queue: DispatchQueue(label: "mirrorhowl.interfaces"))
    }

    func infrastructure() -> [NWInterface] { lock.withLock { others } }

    deinit { monitor.cancel() }
}
