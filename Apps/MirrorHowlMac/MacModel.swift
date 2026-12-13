import AppKit
import Foundation
import Network
import Observation
import SwiftUI
import MirrorHowlKit

/// The Mac app's state: pairing, connected iPads and the MCP server.
@MainActor
@Observable
final class MacModel {
    static let macName = Host.current().localizedName ?? "Mac"
    /// A random id made once, in the pairing link and the Bonjour advert.
    static let macId: String = {
        if let id = UserDefaults.standard.string(forKey: "macId") { return id }
        let id = UUID().uuidString
        UserDefaults.standard.set(id, forKey: "macId")
        return id
    }()

    var listenerStatus = "Starting"
    var pairing: PairingBook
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
    /// Files received from devices, newest first (with the sender, when it was recorded).
    var received: [ReceivedFileInfo] = []
    /// Recordings in ~/Movies/Mirror Howl, newest first, with the device recorded where known.
    var recordings: [ReceivedFileInfo] = []
    /// Screenshots Mirror Howl saved in the Mac's screenshot folder, newest first (only these, never the folder's others).
    var screenshots: [ReceivedFileInfo] = []
    @ObservationIgnored private var takenScreenshots = TakenScreenshots.decode(UserDefaults.standard.data(forKey: MacModel.screenshotsKey))
    @ObservationIgnored private var recordingOrigins = ReceivedOrigins.decode(UserDefaults.standard.data(forKey: MacModel.recordingOriginsKey))
    /// Which device sent each received file, saved with the settings (the device panels list their own files).
    @ObservationIgnored private var receivedOrigins = ReceivedOrigins.decode(UserDefaults.standard.data(forKey: MacModel.receivedOriginsKey))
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

    /// Settings, Devices, Appearance: every window follows it (the device frame and its toolbar stay black).
    var appearance: AppAppearance = UserDefaults.standard.string(forKey: "appearance").flatMap(AppAppearance.init(rawValue:)) ?? .system {
        didSet {
            UserDefaults.standard.set(appearance.rawValue, forKey: "appearance")
            appearance.apply()
        }
    }

    @ObservationIgnored private var server: MirrorServer?
    @ObservationIgnored private let udpVideo = UDPVideoServer()
    @ObservationIgnored private var peers: [UUID: PeerConnection] = [:]
    /// Files passed from one device to another (docs/file-sharing.md).
    @ObservationIgnored let fileRelay = FileRelay()

    init() {
        let saved = UserDefaults.standard.data(forKey: "pairedDevices").flatMap { try? JSONDecoder().decode([PairedDevice].self, from: $0) } ?? []
        pairing = PairingBook(devices: saved)
        refreshNames()
        // Something is held for a device whose app is closed: its broadcast extension (if it is sharing) shows a
        // notification, so the person knows to open Mirror Howl.
        fileRelay.onHeld = { [weak self] recipient, notice in
            Task { @MainActor in
                guard let self else { return }
                for peer in self.peers.values where peer.deviceId == recipient && peer.role == .broadcast
                    && peer.features.contains(MirrorProtocol.featureItemWaiting) {
                    peer.send(.json(.itemWaiting, notice))
                }
            }
        }
    }

    // MARK: Pairing by approval (ApprovalPairingHost.swift)

    /// A device that picked this Mac and waits for the user's Allow.
    var incomingApproval: IncomingApproval?
    /// Devices open nearby and not paired (their `_mirrorhowl-dev._tcp` adverts).
    var available: [AvailableDevice] = []
    /// Invites this Mac sent, by device id.
    var invites: [String: OutgoingInvite] = [:]
    @ObservationIgnored var approvalGate = ApprovalGate()
    @ObservationIgnored var availableEndpoints: [String: NWEndpoint] = [:]
    @ObservationIgnored var inviteConnections: [String: FrameConnection] = [:]
    @ObservationIgnored let availableBrowser = AvailableBrowser()

    @ObservationIgnored private var started = false

    // MARK: Device windows (opened only on Open; closing one keeps the device connected)

    /// The device paired last and when (any way: code, QR, approval), so the pairing window can close; re-pairing a
    /// known device does not change the device count.
    private(set) var lastPaired: (name: String, at: Date)?
    /// A device window to open, picked up by a view that can open windows (MenuBarLabel).
    var windowRequest: (deviceId: String, at: Date)?
    /// SwiftUI's openWindow, kept by the first view that appears (the device list or the menu bar icon), so the model can
    /// open a device window at any time. The menu bar icon's `onChange` is not reliable: macOS may draw it as a picture.
    @ObservationIgnored var openWindowAction: OpenWindowAction?

    /// Opens (or brings forward) a device's window from the model.
    func requestWindow(of deviceId: String) {
        networkLog.info("open window of \(deviceId, privacy: .public) (\(self.openWindowAction == nil ? "by request" : "directly", privacy: .public))")
        if let open = openWindowAction {
            showWindow(of: deviceId) { open(value: $0) }
        } else {
            windowRequest = (deviceId, Date())
        }
    }
    /// Devices just paired, or started from the device list or the menu: their window opens when the first picture
    /// arrives. Automatic starts do not add to it.
    @ObservationIgnored var openWhenSharing: Set<String> = []

    /// Called on every successful pairing.
    func notePaired(_ device: PairedDevice) {
        lastPaired = (device.name, Date())
        openWhenSharing.insert(device.deviceId)
    }

    /// The device's first picture arrived: open its window if it was just paired or the person started sharing.
    func sharingStarted(_ deviceId: String) {
        guard openWhenSharing.remove(deviceId) != nil else { return }
        networkLog.info("first picture from \(deviceId, privacy: .public): opening its window")
        requestWindow(of: deviceId)
    }

    /// Start Sharing from the device list or the menu: starts sharing, and the device's window opens once the first
    /// picture arrives (at once when it is already shared). If starting fails the window stays closed.
    func startSharingAndOpen(_ device: DeviceController) {
        guard !device.hasScreen else { requestWindow(of: device.id); return }
        networkLog.info("start sharing \(device.id, privacy: .public): its window opens with the first picture")
        openWhenSharing.insert(device.id)
        run(on: device) { [weak self] in
            do {
                return try await device.startScreenShare()
            } catch {
                self?.openWhenSharing.remove(device.id)
                throw error
            }
        }
    }

    /// Devices whose mirror window is open (the list says "Showing").
    private(set) var shownDevices: Set<String> = []
    @ObservationIgnored private var deviceWindows: [String: WeakWindow] = [:]

    /// The device list window, if one is open (so "show the list" focuses it instead of opening another).
    @ObservationIgnored weak var listWindow: NSWindow?

    /// The device list in front: the open one, else a new one (`create` is SwiftUI's openWindow).
    func showList(create: () -> Void) {
        NSApp.activate()
        guard let window = listWindow, window.isVisible || window.isMiniaturized else { create(); return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func windowAppeared(_ window: NSWindow, deviceId: String) {
        deviceWindows[deviceId] = WeakWindow(window: window)
        shownDevices.insert(deviceId)
    }

    func windowClosed(deviceId: String, window: NSWindow) {
        guard deviceWindows[deviceId]?.window === window else { return }
        deviceWindows[deviceId] = nil
        shownDevices.remove(deviceId)
    }

    /// Open: the device's window in front of everything on the current Space, restored if minimized, created if it
    /// was closed (`create` is SwiftUI's openWindow).
    func showWindow(of deviceId: String, create: (String) -> Void) {
        NSApp.activate()
        guard let window = deviceWindows[deviceId]?.window, window.isVisible || window.isMiniaturized else {
            create(deviceId)
            return
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        // Bring it to this Space only for this call; normally a window stays on its own Space.
        let behavior = window.collectionBehavior
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { window.collectionBehavior = behavior }
    }

    var selectedDevice: DeviceController? {
        devices.first { $0.id == selectedDeviceId } ?? devices.first
    }

    var connectedDevices: [DeviceController] { devices.filter(\.isConnected) }

    func start() {
        guard !started else { return } // every window calls this
        started = true
        let server = MirrorServer(serviceName: Self.macName, macId: Self.macId)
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
            listenerStatus = "Devices can't find this Mac right now. Restart Mirror Howl."
        }
        appearance.apply()
        appLock.start()
        macCamera.start(model: self)
        if CameraExtensionInstaller.isInApplicationsFolder { LegacyMigration.retireOldCamera() }
        mcp.onToolCall = { [weak self] tool in self?.noteAgentTool(tool) }
        mcp.start(hub: MacDeviceHub(model: self))
        loadReceived()
        loadRecordings()
        loadScreenshots()
        // Files moved or deleted in Finder leave the lists when the app comes to the front again.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.loadReceived()
                self?.loadRecordings()
                self?.loadScreenshots()
            }
        }
        startBrowsingAvailable()
        #if DEBUG
        MainThreadWatchdog.shared.start()
        #endif
    }

    // MARK: Received files

    private func loadReceived() {
        guard let folder = try? MacFolders.received(),
              let urls = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                                                                       options: [.skipsHiddenFiles]) else { return }
        receivedOrigins.prune(keeping: Set(urls.map(\.lastPathComponent)))
        saveReceivedOrigins()
        hiddenReceived.prune(keeping: Set(urls.map(\.path)))
        saveHiddenReceived()
        received = hiddenReceived.visible(receivedOrigins.apply(to: urls.map { url in
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return ReceivedFileInfo(name: url.lastPathComponent, path: url.path, size: Int64(v?.fileSize ?? 0),
                                    receivedAt: v?.contentModificationDate ?? .distantPast, from: "")
        })).sorted { $0.receivedAt > $1.receivedAt }
    }

    private static let receivedOriginsKey = "receivedOrigins"

    // MARK: Recordings

    private static let recordingOriginsKey = "recordingOrigins"

    private func loadRecordings() {
        let folder = RecordingNames.folder()
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                                                                 options: [.skipsHiddenFiles])) ?? []
        let movies = urls.filter { ["mov", "mp4"].contains($0.pathExtension.lowercased()) }
        recordingOrigins.prune(keeping: Set(movies.map(\.lastPathComponent)))
        UserDefaults.standard.set(recordingOrigins.encoded(), forKey: Self.recordingOriginsKey)
        hiddenRecordings.prune(keeping: Set(movies.map(\.path)))
        saveHiddenRecordings()
        recordings = hiddenRecordings.visible(recordingOrigins.apply(to: movies.map { url in
            let v = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return ReceivedFileInfo(name: url.lastPathComponent, path: url.path, size: Int64(v?.fileSize ?? 0),
                                    receivedAt: v?.contentModificationDate ?? .distantPast, from: "")
        })).sorted { $0.receivedAt > $1.receivedAt }
    }

    /// Recordings taken off the lists (the movies stay in Movies, Mirror Howl).
    private static let hiddenRecordingsKey = "hiddenRecordings"
    @ObservationIgnored private var hiddenRecordings = HiddenReceivedFiles(paths: UserDefaults.standard.stringArray(forKey: MacModel.hiddenRecordingsKey) ?? [])

    private func saveHiddenRecordings() {
        UserDefaults.standard.set(hiddenRecordings.array, forKey: Self.hiddenRecordingsKey)
    }

    /// Takes recordings off the lists only; the movies stay in Movies, Mirror Howl.
    func removeRecordings(_ files: [ReceivedFileInfo]) {
        let paths = Set(files.map(\.path))
        hiddenRecordings.hide(paths)
        saveHiddenRecordings()
        recordings.removeAll { paths.contains($0.path) }
    }

    /// A recording finished: list its files under the device's Recordings.
    func recordingSaved(_ result: RecordingResult, device: DeviceController) {
        for url in result.files {
            recordingOrigins.record(name: url.lastPathComponent, deviceId: device.id, deviceName: device.name)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            hiddenRecordings.unhide(url.path)
            recordings.removeAll { $0.path == url.path }
            recordings.insert(ReceivedFileInfo(name: url.lastPathComponent, path: url.path, size: Int64(size), receivedAt: Date(),
                                               from: device.name, deviceId: device.id), at: 0)
        }
        UserDefaults.standard.set(recordingOrigins.encoded(), forKey: Self.recordingOriginsKey)
        saveHiddenRecordings()
    }

    // MARK: Screenshots

    private static let screenshotsKey = "takenScreenshots"

    /// The saved screenshots whose files are still where they were saved.
    private func loadScreenshots() {
        takenScreenshots.prune { FileManager.default.fileExists(atPath: $0) }
        saveScreenshots()
    }

    private func saveScreenshots() {
        UserDefaults.standard.set(takenScreenshots.encoded(), forKey: Self.screenshotsKey)
        screenshots = takenScreenshots.files
    }

    /// A screenshot was saved from a device's window: list it with the received files.
    func screenshotSaved(_ url: URL, device: DeviceController) {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        takenScreenshots.add(ReceivedFileInfo(name: url.lastPathComponent, path: url.path, size: Int64(size), receivedAt: Date(),
                                              from: device.name, deviceId: device.id))
        saveScreenshots()
    }

    /// Takes screenshots off the lists only; the files stay in the screenshot folder.
    func removeScreenshots(_ files: [ReceivedFileInfo]) {
        takenScreenshots.remove(Set(files.map(\.path)))
        saveScreenshots()
    }

    private func saveReceivedOrigins() {
        UserDefaults.standard.set(receivedOrigins.encoded(), forKey: Self.receivedOriginsKey)
    }

    /// Paths taken off the Received lists (the files stay in the folder).
    private static let hiddenRecentKey = "hiddenRecentFiles"
    @ObservationIgnored private var hiddenReceived = HiddenReceivedFiles(paths: UserDefaults.standard.stringArray(forKey: MacModel.hiddenRecentKey) ?? [])

    private func saveHiddenReceived() {
        UserDefaults.standard.set(hiddenReceived.array, forKey: Self.hiddenRecentKey)
    }

    /// Takes files off the Received lists only; they stay in Downloads.
    func removeFromRecent(_ files: [ReceivedFileInfo]) {
        let paths = Set(files.map(\.path))
        hiddenReceived.hide(paths)
        saveHiddenReceived()
        received.removeAll { paths.contains($0.path) }
    }

    /// Moves received files or recordings to the Trash (the user confirmed) and off the lists.
    func trash(_ files: [ReceivedFileInfo]) {
        var failed: Error?
        for file in files {
            do {
                try FileManager.default.trashItem(at: URL(fileURLWithPath: file.path), resultingItemURL: nil)
                received.removeAll { $0.path == file.path }
                recordings.removeAll { $0.path == file.path }
                if takenScreenshots.files.contains(where: { $0.path == file.path }) { removeScreenshots([file]) }
            } catch {
                failed = error
            }
        }
        if let failed { toast = FriendlyError.text(for: failed, device: "Mac", context: "move to Trash") }
    }

    /// Takes the selected rows of a list off it: files, recordings and screenshots (they stay in their folders) and
    /// links or texts.
    func removeFromList(_ entries: Set<ReceivedEntry>) {
        var paths: Set<String> = [], movies: Set<String> = [], shots: Set<String> = [], ids: Set<UUID> = []
        for entry in entries {
            switch entry {
            case .file(let path): paths.insert(path)
            case .recording(let path): movies.insert(path)
            case .screenshot(let path): shots.insert(path)
            case .item(let id): ids.insert(id)
            }
        }
        if !paths.isEmpty { removeFromRecent(received.filter { paths.contains($0.path) }) }
        if !movies.isEmpty { removeRecordings(recordings.filter { movies.contains($0.path) }) }
        if !shots.isEmpty { removeScreenshots(screenshots.filter { shots.contains($0.path) }) }
        if !ids.isEmpty { removeReceivedItems(ids) }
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
            receivedOrigins.record(name: url.lastPathComponent, deviceId: device.id, deviceName: device.name)
            saveReceivedOrigins()
            // A name taken off the list before and received again is listed again.
            hiddenReceived.unhide(url.path)
            saveHiddenReceived()
            received.removeAll { $0.path == url.path }
            received.insert(ReceivedFileInfo(name: url.lastPathComponent, path: url.path, size: begin.size, receivedAt: Date(), from: device.name,
                                             deviceId: device.id), at: 0)
            device.showToast("Received \(url.lastPathComponent)", seconds: 6, action: .reveal(url))
        case .failed(let id, _, let error, _):
            device.finishTransfer("in-\(id)", status: "Failed: \(error)")
        }
    }

    // MARK: Pairing

    var pairingCode: String? { pairing.code }

    /// The QR code's link for the current code: this Mac's name, id, addresses and port (docs/protocol.md).
    var pairLink: PairLink? {
        guard let code = pairing.code else { return nil }
        return PairLink(name: Self.macName, id: Self.macId, code: code, hosts: NetworkAddresses.localIPv4(), port: server?.port)
    }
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
        if let d = device(deviceId), d.recording.isRecording { Task { await d.recording.stop(reason: "Recording stopped: the device was removed.") } }
        pairing.forget(deviceId: deviceId)
        UserDefaults.standard.removeObject(forKey: DeviceController.userStoppedKey(deviceId))
        savePairing()
        for peer in peers.values where peer.deviceId == deviceId {
            peer.sendAndClose(.json(.goodbye, Goodbye(reason: "This Mac forgot this device. Pair again.")))
        }
    }

    func savePairing() {
        refreshNames()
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
            case .pairApprovalRequest:
                guard let request = try? frame.decodeJSON(PairApprovalRequest.self) else { networkLog.error("bad pairApprovalRequest, closing"); peer.close(); return }
                networkLog.info("pairApprovalRequest from \(request.deviceName, privacy: .public) at \(peer.remoteHost ?? "?", privacy: .public)")
                Task { @MainActor in self.approvalRequested(request, from: peer) }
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
        case .audioFrame:
            // Straight from this queue to the live player and a running recording (no main-thread hop per run).
            if let audio = try? AudioFrame(decoding: frame.payload), let id = peer.deviceId {
                DeviceSoundRoutes.shared.deliver(audio, from: id)
            }
        case .audioStatus:
            if let status = try? frame.decodeJSON(AudioStatus.self), let id = peer.deviceId {
                Task { @MainActor in self.device(id)?.sound.status(status) }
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
        case .confirmBroadcastSheet:
            if let id = peer.deviceId { Task { @MainActor in self.device(id)?.confirmSheetOpenedByApp() } }
        case .controlResult, .uiTree:
            if let id = peer.deviceId { Task { @MainActor in self.device(id)?.android.handle(frame) } }
        case .controlState:
            if let state = try? frame.decodeJSON(AndroidControlState.self), let id = peer.deviceId {
                Task { @MainActor in self.device(id)?.controlStateChanged(state) }
            }
        case .broadcastSheetShown:
            if let sheet = try? frame.decodeJSON(SheetFrame.self), let id = peer.deviceId {
                Task { @MainActor in self.device(id)?.sheetShown(sheet) }
            }
        case .appState:
            if let state = try? frame.decodeJSON(AppState.self), let id = peer.deviceId {
                Task { @MainActor in self.device(id)?.appStateChanged(state) }
            }
        case .fileBegin, .fileChunk, .fileEnd, .fileCancel:
            guard peer.role == .app || peer.role == .share, let id = peer.deviceId else { return }
            if fileRelay.handle(frame, from: peer) { return }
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
        case .shareItem:
            guard peer.role == .app || peer.role == .share, let id = peer.deviceId else { return }
            if fileRelay.handle(frame, from: peer) { return }
            guard let item = try? frame.decodeJSON(ShareItem.self) else { return }
            Task { @MainActor in
                let error = self.shareItemReceived(item, deviceId: id)
                peer.send(.json(.fileAck, FileAck(transferId: item.itemId, ok: error == nil, error: error), channel: .file))
            }
        case .fileAck:
            if fileRelay.handle(frame, from: peer) { return }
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
            peer.sendAndClose(.json(.authResult, AuthResult(ok: false, error: "This Mac does not know this device any more. Forget the Mac in Mirror Howl on the device and pair again.")))
            return
        }
        peer.features = Set(hello.features ?? [])
        attach(peer, deviceId: paired.deviceId, name: hello.deviceName, role: hello.role)
        peer.send(.json(.authResult, AuthResult(ok: true, macName: Self.macName, connection: connectionMode, features: MirrorProtocol.features)))
        broadcastPeerState()
        // Files, links and texts held while its app was away go out now.
        if hello.role == .app { fileRelay.releaseHeld(for: paired.deviceId) }
        // The share extension only sends files: no video, so no UDP.
        if hello.role != .share { offerUDP(peer, token: paired.token, deviceId: paired.deviceId, role: hello.role) }
    }

    private func pair(_ request: PairRequest, from peer: PeerConnection) {
        switch pairing.pair(request) {
        case .paired(let device):
            completePairing(device, over: peer)
        case .rejected(let reason):
            networkLog.error("pairing rejected for \(request.deviceName, privacy: .public): \(reason, privacy: .public)")
            peer.sendAndClose(.json(.pairResult, PairResult(ok: false, error: reason)))
        }
    }

    /// A device is now paired (typed code or approval) on this connection: it is trusted and stays open as the app's.
    func completePairing(_ device: PairedDevice, over peer: PeerConnection) {
        networkLog.info("paired \(device.name, privacy: .public)")
        savePairing()
        notePaired(device)
        showPairing = false
        attach(peer, deviceId: device.deviceId, name: device.name, role: .app)
        peer.send(.json(.pairResult, PairResult(ok: true, token: device.token, macName: Self.macName, features: MirrorProtocol.features)))
        offerUDP(peer, token: device.token, deviceId: device.deviceId, role: .app)
        broadcastPeerState()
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
        controller.onSharingStarted = { [weak self] in self?.sharingStarted(deviceId) }
        controller.recording.onSaved = { [weak self] result, device in self?.recordingSaved(result, device: device) }
        controller.onScreenshotSaved = { [weak self, weak controller] url in if let controller { self?.screenshotSaved(url, device: controller) } }
        controller.onIdentityChange = { [weak self] in self?.refreshNames() }
        if role == .app { fileRelay.register(peer, deviceId: deviceId) }
        refreshNames()
        controller.attach(peer, role: role)
    }

    // MARK: Links and text (like AirDrop)

    /// Links and texts received from devices, newest first (Received Files lists them).
    private(set) var receivedItems = ReceivedShareItems.decode(UserDefaults.standard.data(forKey: "receivedShareItems")).items
    @ObservationIgnored private var receivedItemsStore = ReceivedShareItems.decode(UserDefaults.standard.data(forKey: "receivedShareItems"))

    private func itemsChanged() {
        receivedItems = receivedItemsStore.items
        UserDefaults.standard.set(receivedItemsStore.encoded(), forKey: "receivedShareItems")
    }

    /// Received links open in the default browser by themselves (http and https only). On unless turned off.
    var openReceivedLinks: Bool = UserDefaults.standard.object(forKey: "openReceivedLinks") as? Bool ?? true {
        didSet { UserDefaults.standard.set(openReceivedLinks, forKey: "openReceivedLinks") }
    }

    /// A link or text from a device: a web link opens (if allowed), text goes to the clipboard; both are listed.
    /// Returns why it was refused, or nil.
    func shareItemReceived(_ item: ShareItem, deviceId: String) -> String? {
        if let problem = ShareItems.problem(item) { return problem }
        let name = displayName(deviceId)
        receivedItemsStore.add(ReceivedShareItem(kind: item.kind, text: item.text, title: item.title, from: name, deviceId: deviceId))
        itemsChanged()
        switch item.kind {
        case .link:
            if openReceivedLinks, let url = ShareItems.webURL(item.text) {
                NSWorkspace.shared.open(url)
                device(deviceId)?.showToast("Opened a link from \(name)")
            } else {
                device(deviceId)?.showToast("Link from \(name) is in Received Files")
            }
        case .text:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.text, forType: .string)
            device(deviceId)?.showToast("Text from \(name) copied")
        }
        networkLog.info("received a \(item.kind.rawValue, privacy: .public) from \(name, privacy: .public)")
        return nil
    }

    /// Opens a received link again (web links only) or copies a received text again.
    func reuse(_ item: ReceivedShareItem) {
        switch item.kind {
        case .link:
            if let url = ShareItems.webURL(item.text) { NSWorkspace.shared.open(url) } else { copy(item.text) }
        case .text:
            copy(item.text)
        }
    }

    func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func removeReceivedItems(_ ids: Set<UUID>) {
        receivedItemsStore.remove(ids: ids)
        itemsChanged()
    }

    // MARK: Device-to-device sharing

    /// The Mac's own key; every pair's secret for direct sharing comes from it and both pairing tokens.
    private static var peerMasterKey: Data {
        if let saved = UserDefaults.standard.string(forKey: "peerMasterKey").flatMap({ Data(base64Encoded: $0) }), saved.count == 32 { return saved }
        let key = PeerSecrets.makeMasterKey()
        UserDefaults.standard.set(key, forKey: "peerMasterKey")
        return Data(base64Encoded: key)!
    }

    /// Tells every device app that reads them which other devices are connected now (`peerList`), and gives it the
    /// secrets for each other paired device (`peerCredentials`, app connections only). Each is sent only when it
    /// changed for that connection. Called when devices connect, leave, pair, are forgotten or renamed.
    func broadcastPeerState() {
        fileRelay.setNames(displayNames)
        let receivers = fileRelay.receivers()
        for peer in peers.values {
            guard let id = peer.deviceId, peer.role == .app || peer.role == .share, peer.features.contains(MirrorProtocol.featurePeers) else { continue }
            // A connection that can wait also gets the paired devices whose app is away (the Mac holds what goes there).
            let away = peer.features.contains(MirrorProtocol.featureHold)
                ? pairing.devices.map(\.deviceId).filter { $0 != id && !receivers.contains($0) } : []
            let list = PeerList(peers: (receivers.filter { $0 != id }.map { PeerInfo(id: $0, name: displayName($0), family: family(of: $0) ?? .ipad) }
                + away.map { PeerInfo(id: $0, name: displayName($0), family: family(of: $0) ?? .ipad, away: true) })
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
            sendIfChanged(.json(.peerList, list), to: peer)
            guard peer.role == .app, let me = pairing.devices.first(where: { $0.deviceId == id }) else { continue }
            let credentials = PeerSecrets.credentials(for: me, among: pairing.devices, master: Self.peerMasterKey,
                                                      name: { self.displayName($0.deviceId) }, family: { self.family(of: $0.deviceId) ?? .ipad })
            sendIfChanged(.json(.peerCredentials, credentials), to: peer)
        }
    }

    private func sendIfChanged(_ frame: Frame, to peer: PeerConnection) {
        guard peer.lastPeerMessages[frame.type] != frame.payload else { return }
        peer.lastPeerMessages[frame.type] = frame.payload
        peer.send(frame)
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
        fileRelay.connectionClosed(peer)
        if incomingApproval?.peer === peer { incomingApproval = nil } // the device gave up waiting
        peers.removeValue(forKey: peer.id)
        if peer.role == .app { broadcastPeerState() }
        guard let id = peer.deviceId, let controller = device(id) else { return }
        controller.detach(peer)
    }

    func device(_ id: String) -> DeviceController? { devices.first { $0.id == id } }

    /// iPhone or iPad: from the connected device, else as remembered from its last connection (nil if never seen).
    func family(of id: String) -> DeviceFamily? {
        if let info = device(id)?.info { return info.family }
        return UserDefaults.standard.string(forKey: Self.familyKey(id)).flatMap(DeviceFamily.init(rawValue:))
    }

    /// Where a device's family is remembered (set when it connects, or from its advert when it pairs).
    static func familyKey(_ id: String) -> String { "deviceFamily.\(id)" }
    static func modelKey(_ id: String) -> String { "deviceModel.\(id)" }
    static func customNameKey(_ id: String) -> String { "customName.\(id)" }

    // MARK: Names people see

    /// Display name per paired device: same names told apart by model, else by a piece of the id (DeviceNames).
    private(set) var displayNames: [String: String] = [:]

    func displayName(_ id: String) -> String {
        displayNames[id] ?? device(id)?.reportedName ?? pairing.devices.first { $0.deviceId == id }?.name ?? "Device"
    }

    private func nameEntry(id: String, name: String, model: String? = nil) -> DeviceNames.Entry {
        DeviceNames.Entry(id: id, name: device(id)?.reportedName ?? name,
                          model: model ?? device(id)?.info?.model ?? UserDefaults.standard.string(forKey: Self.modelKey(id)) ?? "",
                          custom: UserDefaults.standard.string(forKey: Self.customNameKey(id)))
    }

    /// Recomputes every display name (a device connected, changed its name, was renamed, paired or forgotten).
    func refreshNames() {
        displayNames = DeviceNames.display(pairing.devices.map { nameEntry(id: $0.deviceId, name: $0.name) })
        for d in devices { d.name = displayNames[d.id] ?? d.reportedName }
        broadcastPeerState()
    }

    /// Rename on the Mac (empty: the device's own name again). Used everywhere, MCP included.
    func rename(_ id: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(trimmed.isEmpty ? nil : trimmed, forKey: Self.customNameKey(id))
        refreshNames()
    }

    /// A device not paired yet (Available, an approval prompt), told apart from the paired ones.
    func displayName(unpairedId id: String, name: String, model: String) -> String {
        let entries = pairing.devices.filter { $0.deviceId != id }.map { nameEntry(id: $0.deviceId, name: $0.name) }
            + [DeviceNames.Entry(id: id, name: name, model: model)]
        return DeviceNames.display(entries)[id] ?? name
    }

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

    func control(deviceId: String?) async throws -> DeviceControl {
        try await model.controller(for: deviceId).control()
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

    func startRecording(deviceId: String?, mode: RecordingMode?, sound: Bool?) async throws -> RecordingInfo {
        try await model.controller(for: deviceId).recording.start(mode: mode, sound: sound)
    }

    func stopRecording(deviceId: String?) async throws -> RecordingInfo {
        let device = try await model.controller(for: deviceId)
        guard let info = await device.recording.stop() else { throw HubError("\(await device.name) is not being recorded. Call start_recording first.") }
        return info
    }

    func setDeviceSound(deviceId: String?, on: Bool?, volume: Double?) async throws -> DeviceSoundInfo {
        try await model.controller(for: deviceId).sound.set(on: on, volume: volume)
    }

    func deviceFamily(deviceId: String?) async -> DeviceFamily {
        (try? await model.controller(for: deviceId).family) ?? .ipad
    }

    func receivedFiles() async -> [ReceivedFileInfo] {
        await model.received
    }
}

/// A window known by device id without keeping it alive.
struct WeakWindow {
    weak var window: NSWindow?
}

/// System, Light or Dark for the app's windows.
enum AppAppearance: String, CaseIterable {
    case system, light, dark

    var title: String { rawValue.capitalized }

    @MainActor func apply() {
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}
