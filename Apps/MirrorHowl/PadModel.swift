import AVFAudio
import Foundation
import Network
import Observation
import Photos
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import MirrorHowlKit

/// A Mac found on the local network.
struct DiscoveredMac: Identifiable, Hashable, Sendable {
    var name: String
    var endpoint: NWEndpoint
    /// The Mac's id from its advert (`id` in the TXT record), matched against a pairing link.
    var macId: String?
    /// More places to try after `endpoint` (the addresses in a pairing link).
    var extraEndpoints: [NWEndpoint] = []
    var id: String { name }
}

@MainActor
@Observable
final class PadModel {
    let settings = SharedSettings()

    var macs: [DiscoveredMac] = []

    var isPaired: Bool
    var macName: String?
    var connectionStatus = "Not connected"
    var isConnected = false

    var pairingTarget: DiscoveredMac?
    var isPairing = false
    var pairingError: String?
    /// Pairing by approval, asked from here: the number both screens show while the Mac's user decides.
    var approvalNumber: String?
    /// A pairing link (QR code) waiting for "Pair with ...?".
    var pendingLink: PairLink?
    /// A Mac asking to pair (its user clicked Pair on this device): Allow or Don't Allow here.
    var incomingInvite: IncomingInvite?
    /// The invite allowed here, waiting for the Mac's token.
    @ObservationIgnored var acceptedInvite: IncomingInvite?
    /// Advertises this device to Macs while it is not paired (DevicePairing.swift).
    @ObservationIgnored let advertiser = DeviceAdvertiser()

    /// Off until the user or the Mac turns it on. Never remembered between launches.
    var cameraOn = false
    var cameraPosition: CameraStreamer.Position = .front
    var cameraError: String?

    /// The one message at the top of the screen (plain words, one at a time). Clears itself when the problem is fixed.
    var banner: FriendlyError.Message?
    /// The connection problem being reported for the paired Mac (nil while connecting quietly or connected). The Mac
    /// row's status says the state; the banner says why and what to do.
    var macProblem: FriendlyError.Kind?
    /// "Paired, connected", "Paired, connecting…", "Paired, Mac not found" or "Paired, Local Network off".
    var macStatus: String { ReconnectNotice.rowStatus(connected: isConnected, problem: macProblem) }

    /// Opens the system's sharing sheet with Mirror Howl chosen; iOS always asks there. A connected Mac with fast touch
    /// taps the sheet's Start Sharing for the user, so one tap here is enough.
    func startSharing() {
        if isConnected { control?.send(Frame(type: .confirmBroadcastSheet)) }
        openPicker()
        // "Sharing" with a spinner until the broadcast runs (or 30 s, when the sheet was cancelled).
        isStartingShare = true
        Task { @MainActor in
            for _ in 0..<60 where !self.isSharing { try? await Task.sleep(for: .milliseconds(500)) }
            self.isStartingShare = false
        }
    }

    /// Start Sharing was tapped and the broadcast is not running yet.
    var isStartingShare = false

    /// Opens the sharing sheet and tells the Mac the moment it is up, so the Mac can tap Start at once. The sheet
    /// belongs to the system (not this app's views): the app sees it as becoming inactive, checked every 10 ms.
    /// Measured on iPhone 16 (iOS 27): a tap right after that takes, while `willResignActiveNotification` comes too
    /// early (taps up to 300 ms after it were ignored). The frame sent is the whole screen; the Mac remembers the
    /// button's spot per model.
    func openPicker() {
        // Already inactive (an alert such as "Live Broadcast ... has stopped" is up): the picker cannot show, and
        // becoming inactive would not mean the sheet is up.
        let wasActive = UIApplication.shared.applicationState == .active
        BroadcastPicker.open()
        guard wasActive else { return }
        Task { @MainActor in
            for _ in 0..<300 {
                try? await Task.sleep(for: .milliseconds(10))
                guard UIApplication.shared.applicationState == .inactive else { continue }
                let size = settings.screenPoints
                let landscape = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.effectiveGeometry.interfaceOrientation.isLandscape }.first ?? false
                let w = landscape ? size.height : size.width, h = landscape ? size.width : size.height
                control?.send(.json(.broadcastSheetShown, SheetFrame(x: 0, y: 0, width: w, height: h)))
                return
            }
        }
    }

    /// Asked by the Mac, often just after an alert closed or the app came to the front: wait up to 1.5 s until the app
    /// is active, so the picker can show and its sheet is reported.
    func openPickerWhenActive() async {
        for _ in 0..<75 where UIApplication.shared.applicationState != .active {
            try? await Task.sleep(for: .milliseconds(20))
        }
        openPicker()
    }

    /// Asks the broadcast extension to end the broadcast, with no system sheet.
    func stopSharing() {
        BroadcastSignal.post(BroadcastSignal.stop)
        // An extension that was killed cannot answer: then the remembered state is stale.
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if self.settings.isBroadcasting, self.isSharing { self.settings.isBroadcasting = false; self.isSharing = false }
        }
    }

    /// Not in the background, as last told to the Mac.
    @ObservationIgnored private var inFront = false
    @ObservationIgnored private var volumeObservation: NSKeyValueObservation?

    /// The app went to the background or came back. The broadcast extension is a separate process and keeps sharing the
    /// screen either way; only the camera depends on the app (iPhone pauses it in the background). The Mac is told
    /// whether the app is in front, so it knows whether to go back to another app after it brought this one forward.
    /// What the Mac is told about the app: in front, sharing, and while in front the system volume (the Mac keeps the
    /// device silent while it plays its sound and puts this level back; the broadcast extension cannot read it).
    private func appState() -> AppState {
        if inFront { watchVolume() }
        return AppState(inFront: inFront, sharing: settings.isBroadcasting,
                        volume: inFront ? Double(AVAudioSession.sharedInstance().outputVolume) : nil)
    }

    /// The volume reads right, and changes are seen, with an active session: an ambient one, mixed with others,
    /// plays nothing and stops no other app.
    private func watchVolume() {
        guard volumeObservation == nil else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.ambient, options: [.mixWithOthers])
        try? session.setActive(true)
        volumeObservation = session.observe(\.outputVolume) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.inFront else { return }
                self.control?.send(.json(.appState, self.appState()))
            }
        }
    }

    func scenePhaseChanged(active: Bool, inFront: Bool) {
        if active != isActive { isActive = active; updateDirectSharing() }
        if active { cameBack() } else if !inFront { leftForBackground() }
        if active {
            isSharing = settings.isBroadcasting // no notifications arrive while suspended
            // The connection may have died while the app was suspended: check it, or reconnect now.
            if isConnected { control?.checkAlive() } else if isPaired, failingSince != nil, connectionStatus != "Connecting" {
                reconnectDelay = 2
                connect()
            }
        }
        if inFront != self.inFront {
            self.inFront = inFront
            control?.send(.json(.appState, appState()))
        }
        guard cameraOn else { return }
        if active {
            clearBanner([.cameraPaused])
        } else if !camera.keepsRunningInBackground {
            show(.cameraPaused)
            let text = FriendlyError.message(.cameraPausedOnMac(device: deviceWord)).text
            control?.send(.json(.cameraStatus, CameraStatus(on: true, position: cameraPosition == .back ? .back : .front, error: text)))
        }
    }

    /// Shows a problem. Repeats of the same message are ignored.
    func show(_ kind: FriendlyError.Kind) {
        if Self.connectionKinds.contains(kind), isPaired, !isConnected { macProblem = kind }
        let m = FriendlyError.message(kind, mac: macName)
        guard banner?.text != m.text else { return }
        banner = m
    }

    /// Problems reaching the paired Mac (the Mac row says them too).
    static let connectionKinds: [FriendlyError.Kind] = [.macNotFound, .localNetworkBlocked, .notPaired, .versionMismatch]

    /// Clears the banner if it is one of these problems (they were fixed).
    func clearBanner(_ kinds: [FriendlyError.Kind]) {
        if let b = banner, kinds.contains(b.kind) { banner = nil }
        if let p = macProblem, kinds.contains(p) { macProblem = nil }
    }

    // Files
    var received: [ReceivedFileInfo] = []
    var transferStatus: String?
    var saveMediaToPhotos: Bool = UserDefaults.standard.bool(forKey: "saveMediaToPhotos") {
        didSet { UserDefaults.standard.set(saveMediaToPhotos, forKey: "saveMediaToPhotos") }
    }
    @ObservationIgnored let uploader = FileUploader()
    // Sharing with other devices (DeviceSharing.swift)
    /// The other devices connected to the Mac now (it relays files to them).
    var macPeers: [PeerInfo] = []
    /// Every other paired device with the secret for direct links, from the Mac.
    var peerCredentials: [PeerCredential] = []
    /// Paired devices found on the network right now, for direct links.
    var directPeers: [String: NWEndpoint] = [:]
    /// The device picked in "Send to" ("mac" for the Mac). Back to the Mac after each send: the next one starts on the
    /// Mac again, never on the last device.
    var sendTargetId = SendTargets.macId
    /// Links and texts received, newest first (Files lists them with Open or Copy).
    var receivedItems = ReceivedShareItems.decode(UserDefaults.standard.data(forKey: "receivedShareItems")).items
    /// The app is in front and active (iOS takes files directly only then).
    @ObservationIgnored var isActive = true
    @ObservationIgnored let peerBrowser = PeerBrowser()
    @ObservationIgnored var peerListener: PeerListener?
    @ObservationIgnored private var receivingName = ""

    /// "iPhone" or "iPad", for wording.
    var deviceWord: String { UIDevice.current.userInterfaceIdiom == .phone ? "iPhone" : "iPad" }

    /// The broadcast extension is sharing the screen (it says so through the App Group).
    var isSharing = false
    @ObservationIgnored private var sharingObserver: BroadcastSignal.Observer?
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var control: MirrorClient?
    @ObservationIgnored private let camera = CameraStreamer()
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    /// The connection used while pairing. Held strongly: nothing else keeps it alive.
    @ObservationIgnored private var pairingClient: MirrorClient?
    @ObservationIgnored private var pairingTimeout: Task<Void, Never>?
    @ObservationIgnored private var failingSince: Date?
    /// Says why the Mac can't be reached once it has been away longer than `ReconnectNotice.quietPeriod`.
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// The last reason a connection failed, for that message.
    @ObservationIgnored private var lastFailure: FriendlyError.Kind = .macNotFound
    /// The person tapped Try Again or Connect Again: the next failure is reported at once.
    @ObservationIgnored private var userAskedToConnect = false
    @ObservationIgnored private var reconnectDelay: Double = 2
    @ObservationIgnored private var keepAwakeGrace: Task<Void, Never>?
    /// Running in the background for a while after leaving the front (`leftForBackground`).
    @ObservationIgnored private var backgroundStay: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var backgroundWatch: Task<Void, Never>?
    @ObservationIgnored private var transferStay: UIBackgroundTaskIdentifier = .invalid
    /// The app closed its Mac connection because iOS is about to suspend it; it connects again when back in front.
    @ObservationIgnored private var closedForBackground = false
    @ObservationIgnored private var askNotificationsWhenBack = false
    /// Notifications were never allowed or refused: Files offers to turn them on.
    var notificationsNotAsked = false
    /// A notification tap: the received item to show in Files (its id or the file's path; "" for the list).
    var focusedReceived: String?
    /// A notification's Open on a file: shown in Quick Look.
    var previewRequest: URL?

    /// Documents/Received: visible in the Files app (On My iPad, Mirror Howl).
    static var receivedFolder: URL {
        URL.documentsDirectory.appendingPathComponent("Received", isDirectory: true)
    }

    init() {
        isPaired = settings.isPaired
        macName = settings.macName
        peerCredentials = settings.peerCredentials
    }

    func start() {
        isSharing = settings.isBroadcasting
        sharingObserver = BroadcastSignal.observe(BroadcastSignal.changed) { [weak self] in
            Task { @MainActor in guard let self else { return }; self.isSharing = self.settings.isBroadcasting }
        }
        saveDeviceDetails()
        startBrowsing()
        loadReceived()
        updateAdvert()
        updateDirectSharing()
        if isPaired { connect() }
        #if DEBUG
        runLaunchSendTest()
        #endif
    }

    /// The extension reads these from the App Group.
    private func saveDeviceDetails() {
        let screen = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
        if let screen {
            let scale = screen.nativeScale
            settings.screenScale = scale
            // UIKit's own point size, upright (bounds follow the interface; nativeBounds / nativeScale is off by a
            // fraction of a point with Display Zoom's More Space).
            let b = screen.bounds.size
            settings.screenPoints = CGSize(width: min(b.width, b.height), height: max(b.width, b.height))
            // Private key, read only for drawing the Mac window's shape (open-source, self-installed build).
            settings.displayCornerRadius = (screen.value(forKey: "_displayCornerRadius") as? NSNumber)?.doubleValue
        }
        settings.deviceName = UIDevice.current.name
        settings.systemVersion = UIDevice.current.systemVersion
        settings.systemName = UIDevice.current.systemName
        settings.family = UIDevice.current.userInterfaceIdiom == .phone ? .iphone : .ipad
        settings.appBundleId = Bundle.main.bundleIdentifier
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
        settings.deviceModel = machine.isEmpty ? UIDevice.current.model : machine
    }

    // MARK: Discovery

    private func startBrowsing() {
        browser?.cancel()
        let params = NWParameters.tcp
        params.includePeerToPeer = true // find the Mac over peer-to-peer Wi-Fi too
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: MirrorProtocol.bonjourType, domain: nil), using: params)
        b.browseResultsChangedHandler = { @Sendable results, changes in
            let found = results.compactMap { r -> DiscoveredMac? in
                guard case .service(let name, _, _, _) = r.endpoint else { return nil }
                var macId: String?
                if case .bonjour(let txt) = r.metadata { macId = txt["id"] }
                return DiscoveredMac(name: name, endpoint: r.endpoint, macId: macId)
            }.sorted { $0.name < $1.name }
            let added = changes.compactMap { change -> String? in
                guard case .added(let r) = change, case .service(let name, _, _, _) = r.endpoint else { return nil }
                return name
            }
            Task { @MainActor in
                self.macs = found
                if !added.isEmpty { self.macsAppeared(added) }
            }
        }
        b.stateUpdateHandler = { @Sendable state in
            Task { @MainActor in
                switch state {
                case .failed(let e), .waiting(let e):
                    // Only Local Network denied is worth saying here; other browse errors pass (logged).
                    let kind = FriendlyError.classify(e, device: self.deviceWord, context: "browse")
                    if kind == .localNetworkBlocked { self.show(kind) }
                case .ready:
                    self.clearBanner([.localNetworkBlocked])
                default: break
                }
            }
        }
        b.start(queue: .main)
        browser = b
    }

    /// The paired Mac's Bonjour service (re)appeared, often because the Mac app just started again. Not connected:
    /// connect now instead of waiting for the next try. Connected: check the connection still answers, since a Mac
    /// that restarted leaves the old one dead.
    private func macsAppeared(_ names: [String]) {
        guard isPaired, let mine = settings.macServiceName, names.contains(mine) else { return }
        if isConnected {
            control?.checkAlive()
        } else if connectionStatus != "Connecting" {
            networkLog.info("the Mac is back on the network: connecting now")
            reconnectDelay = 2
            connect()
        }
    }

    // MARK: Pairing

    /// Pairs with a Mac: by approval (no code: both screens show a number and the Mac's user allows it), or with the
    /// 6-digit code the Mac shows.
    func pair(with mac: DiscoveredMac, code: String?) {
        guard !isPairing else { return }
        pairingError = nil
        approvalNumber = nil
        isPairing = true
        networkLog.info("pairing with \(mac.name, privacy: .public) \(code == nil ? "by approval" : "with a code", privacy: .public)")
        let client: MirrorClient
        if let code {
            client = MirrorClient(opening: .pair(PairRequest(deviceId: settings.deviceId, deviceName: settings.deviceName, code: Pairing.normalize(code: code))))
        } else {
            let nonce = ApprovalPairing.makeNonce()
            client = MirrorClient(opening: .approval(PairApprovalRequest(deviceId: settings.deviceId, deviceName: settings.deviceName,
                                                                         deviceFamily: settings.family.rawValue, model: settings.deviceModel, nonce: nonce)))
            client.onFrame = { @Sendable frame in
                guard frame.type == .pairChallenge, let challenge = try? frame.decodeJSON(PairChallenge.self) else { return }
                let number = ApprovalPairing.comparisonNumber(deviceNonce: nonce, macNonce: challenge.nonce)
                Task { @MainActor in if self.pairingClient === client { self.approvalNumber = number } }
            }
        }
        pairingClient = client
        // Callbacks run on the client's queue; everything that touches the model hops to the main actor.
        client.onPairResult = { @Sendable result, remote in
            Task { @MainActor in self.finishPairing(result, mac: mac, remote: remote, client: client) }
        }
        client.onStateChange = { @Sendable state in
            Task { @MainActor in
                if case .failed(let kind) = state, self.isPairing, self.pairingClient === client {
                    self.endPairing(error: FriendlyError.message(kind).text)
                    if kind == .localNetworkBlocked { self.show(kind) }
                }
            }
        }
        client.connect(to: [mac.endpoint] + mac.extraEndpoints)
        // Never spin forever (the Mac's user gets a minute to allow it).
        pairingTimeout?.cancel()
        pairingTimeout = Task { @MainActor in
            try? await Task.sleep(for: .seconds(code == nil ? ApprovalPairing.timeout + 10 : 15))
            guard !Task.isCancelled, self.isPairing, self.pairingClient === client else { return }
            client.close()
            self.endPairing(error: FriendlyError.message(.macNotFound).text)
        }
    }

    // MARK: Pairing link (QR code)

    /// A scanned or opened `mirrorhowl://pair` link, waiting for the user to confirm.
    func openLink(_ link: PairLink) {
        networkLog.info("pairing link for \(link.name, privacy: .public)")
        pendingLink = link
    }

    /// The Mac of a link: found by its id over Bonjour when it is nearby, else by its name; then its addresses.
    func mac(for link: PairLink) -> DiscoveredMac {
        let hosts: [NWEndpoint] = link.port.flatMap(NWEndpoint.Port.init(rawValue:)).map { port in
            link.hosts.map { NWEndpoint.hostPort(host: NWEndpoint.Host($0), port: port) }
        } ?? []
        var mac = macs.first { !link.id.isEmpty && $0.macId == link.id }
            ?? DiscoveredMac(name: link.name, endpoint: .service(name: link.name, type: MirrorProtocol.bonjourType, domain: "local.", interface: nil))
        mac.extraEndpoints = hosts
        return mac
    }

    /// Cancel in the pairing sheet.
    func cancelPairing() {
        pairingClient?.close()
        endPairing(error: nil)
        pairingTarget = nil
    }

    private func endPairing(error: String?) {
        isPairing = false
        approvalNumber = nil
        pairingError = error
        pairingTimeout?.cancel()
        pairingTimeout = nil
        if let error { networkLog.error("pairing failed: \(error, privacy: .public)") }
        pairingClient = nil
    }

    private func finishPairing(_ result: PairResult, mac: DiscoveredMac, remote: NWEndpoint?, client: MirrorClient) {
        guard pairingClient === client else { return }
        guard result.ok, let token = result.token, !token.isEmpty else {
            client.close()
            endPairing(error: result.error ?? "Pairing failed.")
            return
        }
        endPairing(error: nil)
        storePairing(token: token, serviceName: mac.name, macName: result.macName ?? mac.name, remote: remote)
        pairingTarget = nil
        // The pairing connection is already trusted by the Mac: use it as the control connection.
        control?.close()
        adopt(client)
    }

    /// Keeps the token and where the Mac is (App Group, so the extensions can use them), and stops the advert.
    func storePairing(token: String, serviceName: String, macName: String, remote: NWEndpoint?) {
        networkLog.info("paired with \(serviceName, privacy: .public)")
        settings.token = token
        settings.macServiceName = serviceName
        settings.macName = macName
        if case .hostPort(_, let port)? = remote, let host = NetworkAddresses.hostString(remote) {
            settings.macHost = host
            settings.macPort = Int(port.rawValue)
        }
        isPaired = true
        self.macName = macName
        updateAdvert()
    }

    func forgetMac() {
        stopCamera()
        control?.close(reason: "This \(settings.family.name) forgot the Mac.")
        control = nil
        reconnectTask?.cancel()
        settings.forgetMac()
        noticeTask?.cancel(); noticeTask = nil
        failingSince = nil
        clearBanner(Self.connectionKinds)
        isPaired = false
        macName = nil
        isConnected = false
        macPeers = []
        setPeerCredentials([])
        setKeepAwake(false)
        connectionStatus = "Not connected"
        updateAdvert()
    }

    // MARK: Control connection

    /// Try Again (banner) or Connect Again (Mac row): connect now, and say at once if it still fails.
    func connectAgain() {
        clearBanner(Self.connectionKinds)
        userAskedToConnect = true
        reconnectDelay = 2
        connect()
    }

    func connect() {
        guard let token = settings.token else { return }
        reconnectTask?.cancel()
        control?.close()
        connectionStatus = "Connecting"
        if failingSince == nil { failingSince = Date() }
        scheduleNotice()
        let client = MirrorClient(opening: .hello(Hello(deviceId: settings.deviceId, deviceName: settings.deviceName, token: token, role: .app,
                                                         features: [MirrorProtocol.featurePeers, MirrorProtocol.featureItems, MirrorProtocol.featureHold])))
        adopt(client)
        client.connect(to: settings.macEndpoints())
    }

    private func adopt(_ client: MirrorClient) {
        control = client
        client.onPairResult = nil
        let inbox = FileInbox(directory: Self.receivedFolder)
        let uploader = self.uploader
        client.onFrame = { @Sendable [weak client] frame in
            // On the client's queue.
            switch frame.channel {
            case .file:
                if uploader.handle(frame) { return }
                if frame.type == .shareItem {
                    guard let item = try? frame.decodeJSON(ShareItem.self) else { return }
                    Task { @MainActor in
                        let error = self.itemReceived(item, fallbackFrom: self.macName ?? "Mac")
                        client?.send(.json(.fileAck, FileAck(transferId: item.itemId, ok: error == nil, error: error), channel: .file))
                    }
                    return
                }
                guard let event = inbox.receiver.handle(frame) else { return }
                switch event {
                case .finished(_, _, let ack): client?.send(.json(.fileAck, ack, channel: .file))
                case .failed(_, _, _, let ack?): client?.send(.json(.fileAck, ack, channel: .file))
                default: break
                }
                Task { @MainActor in self.fileEvent(event) }
            default:
                if frame.type == .peerList || frame.type == .peerCredentials {
                    Task { @MainActor in self.peerFrame(frame) }
                    return
                }
                if frame.type == .videoFeedback {
                    if let fb = try? frame.decodeJSON(VideoFeedback.self), fb.channel == Channel.camera.rawValue {
                        Task { @MainActor in self.camera.reportLoss(percent: fb.lossPercent) }
                    }
                    return
                }
                if frame.type == .requestKeyframe {
                    Task { @MainActor in self.camera.resendConfig() }
                    return
                }
                if frame.type == .cameraSettings, let settings = try? frame.decodeJSON(CameraSettings.self) {
                    Task { @MainActor in await self.applyCameraSettings(settings) }
                    return
                }
                if frame.type == .cameraCommand, let cmd = try? frame.decodeJSON(CameraCommand.self) {
                    Task { @MainActor in await self.applyCameraCommand(cmd) }
                    return
                }
                if frame.type == .openBroadcastPicker {
                    Task { @MainActor in await self.openPickerWhenActive() }
                }
            }
        }
        client.onStateChange = { @Sendable state in
            // On the client's queue, where file frames arrive: a connection that ended leaves no partial file behind.
            switch state {
            case .closed, .failed: inbox.receiver.cancelAll()
            default: break
            }
            Task { @MainActor in self.controlStateChanged(state, client: client) }
        }
        if client.isReady { controlStateChanged(.ready, client: client) }
    }

    private func controlStateChanged(_ state: MirrorClient.State, client: MirrorClient) {
        guard client === control else { return }
        switch state {
        case .ready:
            guard !isConnected else { return }
            isConnected = true
            failingSince = nil
            noticeTask?.cancel(); noticeTask = nil
            userAskedToConnect = false
            lastFailure = .macNotFound
            reconnectDelay = 2
            clearBanner(Self.connectionKinds + [.unknown])
            connectionStatus = "Connected"
            setKeepAwake(true)
            sendDeviceInfo()
            // The scene phase is only reported on changes; read it now for this connection.
            inFront = UIApplication.shared.applicationState != .background
            client.send(.json(.appState, appState()))
            if cameraOn { Task { await startCamera() } }
        case .connecting:
            connectionStatus = "Connecting"
        case .failed(let kind):
            isConnected = false
            macPeers = []
            // The Mac no longer knows this device: its secrets for other devices are revoked too.
            if kind == .notPaired { setPeerCredentials([]) }
            keepAwakeWhileReconnecting()
            noteFailure(kind)
            scheduleReconnect()
        case .closed where closedForBackground:
            // Closed on purpose before iOS suspends the app: the Mac holds what is sent here until the app is back.
            isConnected = false
            macPeers = []
            connectionStatus = "Not connected"
        case .closed:
            isConnected = false
            macPeers = []
            keepAwakeWhileReconnecting()
            noteFailure(.macNotFound)
            scheduleReconnect()
        case .idle:
            break
        }
    }

    /// While a Mac is connected, Auto-Lock stays off (only works while this app is in front): someone controlling the
    /// device from the Mac does not touch it, and a lock pauses screen sharing. Restored when the Mac disconnects.
    /// The Mac went away (often the Mac app restarting): Auto-Lock stays off a minute longer, so the device does not
    /// lock (the idle time counts from the last touch, long ago while controlled from the Mac) before it reconnects.
    private func keepAwakeWhileReconnecting() {
        keepAwakeGrace?.cancel()
        keepAwakeGrace = Task { @MainActor in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled, !self.isConnected else { return }
            self.setKeepAwake(false)
        }
    }

    private func setKeepAwake(_ on: Bool) {
        if on { keepAwakeGrace?.cancel(); keepAwakeGrace = nil }
        guard UIApplication.shared.isIdleTimerDisabled != on else { return }
        UIApplication.shared.isIdleTimerDisabled = on
        networkLog.info("Auto-Lock \(on ? "off while the Mac is connected" : "back to normal", privacy: .public)")
    }

    /// Recover quietly: the Mac row says "connecting…" first. A message only when the person must act (Local Network
    /// off, refused), asked with Try Again, or the Mac has been away longer than a Mac app restart takes.
    private func noteFailure(_ kind: FriendlyError.Kind) {
        if failingSince == nil { failingSince = Date() }
        connectionStatus = "Reconnecting"
        lastFailure = kind
        let away = Date().timeIntervalSince(failingSince ?? Date())
        // Already said (and maybe dismissed): don't bring the banner back on every retry.
        if macProblem == kind, !userAskedToConnect { return }
        if ReconnectNotice.shouldShow(kind, failingFor: away, userAsked: userAskedToConnect) {
            userAskedToConnect = false
            show(kind)
        } else {
            scheduleNotice()
        }
    }

    /// After the quiet period, still not connected: say why (also while a slow try is still running).
    private func scheduleNotice() {
        guard noticeTask == nil, let since = failingSince else { return }
        let wait = max(0, ReconnectNotice.quietPeriod - Date().timeIntervalSince(since))
        noticeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self.noticeTask = nil
            guard self.isPaired, !self.isConnected, self.macProblem == nil else { return }
            self.show(self.lastFailure)
        }
    }

    private func scheduleReconnect() {
        guard isPaired else { return }
        camera.stop()
        uploader.failAll(MirrorClient.ClientError(message: FriendlyError.message(.macNotFound).text))
        reconnectTask?.cancel()
        let delay = reconnectDelay
        reconnectDelay = min(30, reconnectDelay * 2) // 2, 4, 8, 16, 30 s
        reconnectTask = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, self.isPaired, !self.isConnected else { return }
            self.connect()
        }
    }

    private func sendDeviceInfo() {
        control?.send(.json(.deviceInfo, settings.deviceInfo(pixelSize: nil, orientation: .up)))
    }

    // MARK: Camera

    func setCamera(_ on: Bool) {
        cameraOn = on
        if on { Task { await startCamera() } } else { stopCamera() }
    }

    func setCameraPosition(_ position: CameraStreamer.Position) {
        cameraPosition = position
        if cameraOn { Task { await startCamera() } }
    }

    /// A camera command from the Mac. Always answers with the resulting state.
    private func applyCameraCommand(_ cmd: CameraCommand) async {
        if let p = cmd.position { cameraPosition = p == .back ? .back : .front }
        if cmd.on {
            cameraOn = true
            await startCamera()
        } else {
            stopCamera()
        }
        sendCameraStatus()
    }

    /// Camera settings from the Mac's Camera panel or an agent. An empty change just asks for the current state.
    private func applyCameraSettings(_ settings: CameraSettings) async {
        let caps = settings.isEmpty ? await camera.currentCapabilities() : await camera.apply(settings)
        control?.send(.json(.cameraCapabilities, caps))
    }

    private func sendCameraStatus() {
        control?.send(.json(.cameraStatus, CameraStatus(on: cameraOn, position: cameraPosition == .back ? .back : .front, error: cameraError)))
    }

    private func startCamera() async {
        guard let control, isConnected else { cameraError = FriendlyError.message(.macNotFound).text; cameraOn = false; return }
        let problem = await camera.start(position: cameraPosition, client: control)
        cameraError = problem.map { FriendlyError.message($0).text }
        if let problem { cameraOn = false; show(problem) }
        sendCameraStatus()
    }

    private func stopCamera() {
        camera.stop()
        cameraOn = false
        cameraError = nil
        sendCameraStatus()
    }

    // MARK: Files

    func loadReceived() {
        let folder = Self.receivedFolder
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                                                                 options: [.skipsHiddenFiles])) ?? []
        received = urls.map { url in
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return ReceivedFileInfo(name: url.lastPathComponent, path: url.path, size: Int64(v?.fileSize ?? 0),
                                    receivedAt: v?.contentModificationDate ?? .distantPast, from: "")
        }.sorted { $0.receivedAt > $1.receivedAt }
    }

    func fileEvent(_ event: FileReceiver.Event) {
        switch event {
        case .started(let begin):
            receivingName = FileNames.sanitize(begin.name)
            transferStatus = "Receiving \(receivingName)"
            stayForTransfer(true)
        case .progress(_, let got, let total):
            transferStatus = "Receiving \(receivingName) (\(total > 0 ? Int(Double(got) * 100 / Double(total)) : 100)%)"
        case .finished(let begin, let url, _):
            transferStatus = "Received \(url.lastPathComponent)" + (begin.fromName.map { " from \($0)" } ?? "")
            received.insert(ReceivedFileInfo(name: url.lastPathComponent, path: url.path, size: begin.size, receivedAt: Date(),
                                             from: begin.fromName ?? macName ?? "Mac", deviceId: begin.from), at: 0)
            if saveMediaToPhotos { Task { await saveToPhotos(url) } }
            notifyReceived(from: begin.fromName ?? macName ?? "Mac", kind: .of(fileName: url.lastPathComponent, contentType: begin.contentType),
                           name: url.lastPathComponent, userInfo: [ItemNotifications.fileKey: url.lastPathComponent])
            stayForTransfer(false)
        case .failed(_, let name, let error, _):
            stayForTransfer(false)
            let kind = FriendlyError.kind(fromText: error, device: deviceWord)
            networkLog.error("receive \(name, privacy: .public) failed: \(error, privacy: .public)")
            transferStatus = nil
            show(kind == .unknown ? .unknown : kind)
        }
    }

    /// Save to Photos from the received list.
    func saveReceivedToPhotos(_ file: ReceivedFileInfo) { Task { await saveToPhotos(URL(fileURLWithPath: file.path)) } }

    private func saveToPhotos(_ url: URL) async {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return }
        let isImage = type.conforms(to: .image), isVideo = type.conforms(to: .movie)
        guard isImage || isVideo else { return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            transferStatus = "Saved in Files."
            show(.photosDenied)
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: isImage ? .photo : .video, fileURL: url, options: nil)
            }
            transferStatus = "Saved \(url.lastPathComponent) to Photos and Files"
        } catch {
            transferStatus = "Saved in Files."
            show(FriendlyError.classify(error, device: deviceWord, context: "save to Photos"))
        }
    }

    /// Sends files one after another to the device picked in "Send to": the Mac (they land in ~/Downloads/Mirror Howl),
    /// another device through the Mac, or another device directly.
    func send(files urls: [URL], securityScoped: Bool) async {
        guard let target = sendTarget else { show(.macNotFound); return }
        defer { sendTargetId = SendTargets.macId }
        if case .direct(let id) = target.route {
            await sendDirect(urls, to: id, securityScoped: securityScoped)
            return
        }
        for url in urls {
            let scoped = securityScoped && url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            await send(file: url, to: target)
        }
    }

    /// Dropped or shared items (iPad drag and drop): copied out, sent, then deleted.
    func send(providers: [NSItemProvider]) async {
        let urls = await SharedItems.load(providers)
        await send(files: urls, securityScoped: false)
        SharedItems.cleanUp(urls)
    }

    private func send(file url: URL, to target: SendTarget) async {
        guard let client = control, isConnected else { show(.macNotFound); return }
        let name = url.lastPathComponent
        var relayTo: String?
        if case .relay(let id) = target.route { relayTo = id }
        let destination = relayTo == nil ? "" : " to \(target.title)"
        transferStatus = "Sending \(name)\(destination)"
        do {
            let ack = try await uploader.send(url, over: client, to: relayTo, progress: { self.transferStatus = "Sending \(name)\(destination) (\($0)%)" },
                                              waiting: { self.transferStatus = $0 })
            if ack.ok, relayTo != nil { transferStatus = "Sent \(name) to \(target.title)" }
            else if ack.ok { transferStatus = "Sent \(name) to the Mac (Downloads, Mirror Howl)" }
            else if relayTo != nil { transferStatus = ack.error ?? "\(target.title) did not take \(name)." }
            else { transferStatus = nil; show(FriendlyError.kind(fromText: ack.error ?? "", device: "Mac")) }
        } catch {
            transferStatus = nil
            show(FriendlyError.classify(error, device: deviceWord, context: "send \(name)"))
        }
    }

    // MARK: In the background

    /// iOS lets the app run a little after it leaves the front (about 30 s): files, links and texts that arrive then
    /// are received and notified. Just before that time runs out, the app closes its connection to the Mac on purpose,
    /// so the Mac knows at once that it is away and holds what is sent here (its broadcast extension, if sharing, says
    /// so in a notification) instead of sending into a suspended app. The iPad camera keeps its connection.
    private func leftForBackground() {
        guard backgroundStay == .invalid else { return }
        backgroundStay = UIApplication.shared.beginBackgroundTask(withName: "Mirror Howl receiving") {
            MainActor.assumeIsolated { self.backgroundTimeEnding() }
        }
        backgroundWatch?.cancel()
        backgroundWatch = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if UIApplication.shared.backgroundTimeRemaining < 5 { self.backgroundTimeEnding(); return }
            }
        }
    }

    private func backgroundTimeEnding() {
        backgroundWatch?.cancel(); backgroundWatch = nil
        let cameraKeepsRunning = cameraOn && camera.keepsRunningInBackground
        if isConnected, !cameraKeepsRunning, UIApplication.shared.applicationState == .background {
            networkLog.info("background time is ending: closing the Mac connection until the app is back")
            closedForBackground = true
            reconnectTask?.cancel()
            control?.close(reason: "Mirror Howl is in the background.")
        }
        stayForTransfer(false)
        if backgroundStay != .invalid { UIApplication.shared.endBackgroundTask(backgroundStay); backgroundStay = .invalid }
    }

    /// Back in front: the connection opens again (ContentView connects when not connected), and the notification
    /// permission is asked if something could not be shown because it was never asked.
    private func cameBack() {
        backgroundWatch?.cancel(); backgroundWatch = nil
        if backgroundStay != .invalid { UIApplication.shared.endBackgroundTask(backgroundStay); backgroundStay = .invalid }
        closedForBackground = false
        if askNotificationsWhenBack { askNotificationsWhenBack = false; Task { await askForNotifications() } }
        Task { await refreshNotificationStatus() }
    }

    /// A file is arriving: keep running until it is saved, within what iOS allows in the background.
    private func stayForTransfer(_ on: Bool) {
        if on, transferStay == .invalid {
            transferStay = UIApplication.shared.beginBackgroundTask(withName: "Mirror Howl file") {
                MainActor.assumeIsolated { self.stayForTransfer(false) }
            }
        } else if !on, transferStay != .invalid {
            UIApplication.shared.endBackgroundTask(transferStay)
            transferStay = .invalid
        }
    }

    // MARK: Notifications

    /// Something arrived while the app is not in front: a notification (if allowed). Never asked yet: asked the next
    /// time the app is in front, since iOS shows the question only then.
    func notifyReceived(from: String, kind: ItemNoticeKind, name: String, userInfo: [String: String]) {
        guard UIApplication.shared.applicationState != .active else { return }
        Task {
            if await ItemNotifications.notAskedYet() { askNotificationsWhenBack = true; return }
            await ItemNotifications.received(from: from, kind: kind, name: name, userInfo: userInfo)
        }
    }

    /// Asks once (iOS shows its question only the first time). Nothing depends on the answer.
    func askForNotifications() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
        await refreshNotificationStatus()
    }

    /// First time the app opens: ask right away, so items that arrive in the background can notify from the start.
    func askForNotificationsIfNeverAsked() async {
        if await ItemNotifications.notAskedYet() { await askForNotifications() } else { await refreshNotificationStatus() }
    }

    func refreshNotificationStatus() async {
        notificationsNotAsked = await ItemNotifications.notAskedYet()
    }

    /// A notification was tapped: show that file, link or text in Files, Received (and open it for Open).
    func showReceived(_ target: NotificationRouter.Target, open: Bool) {
        switch target {
        case .item(let id):
            focusedReceived = id.uuidString
            if open, let item = receivedItems.first(where: { $0.id == id }) { reuse(item) }
        case .file(let name):
            let url = Self.receivedFolder.appendingPathComponent(FileNames.sanitize(name))
            focusedReceived = url.path
            if open { previewRequest = url }
        case .received:
            focusedReceived = ""
        }
    }
}
