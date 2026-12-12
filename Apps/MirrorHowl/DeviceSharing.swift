import Foundation
import Network
import UIKit
import MirrorHowlKit

/// Sending files to other paired devices, through the Mac or directly (docs/file-sharing.md).
extension PadModel {
    /// What "Send to" lists now.
    var sendTargets: [SendTarget] {
        SendTargets.list(macName: macName ?? "Mac", macConnected: isConnected, macPeers: macPeers, credentials: peerCredentials,
                         reachable: Set(directPeers.keys))
    }

    /// Where files go: the picked target while it is available, else the default (the Mac when connected).
    var sendTarget: SendTarget? {
        let targets = sendTargets
        return targets.first { $0.id == sendTargetId && $0.isAvailable } ?? SendTargets.defaultTarget(targets)
    }

    /// `peerList` and `peerCredentials` from the Mac.
    func peerFrame(_ frame: Frame) {
        switch frame.type {
        case .peerList:
            if let list = try? frame.decodeJSON(PeerList.self) { macPeers = list.peers }
        case .peerCredentials:
            if let c = try? frame.decodeJSON(PeerCredentials.self) { setPeerCredentials(c.peers) }
        default:
            break
        }
    }

    func setPeerCredentials(_ peers: [PeerCredential]) {
        guard peers != peerCredentials else { return }
        peerCredentials = peers
        settings.peerCredentials = peers
        updateDirectSharing()
    }

    /// While the app is open and there is another paired device: look for paired devices on the network, and take
    /// files from them (iOS gives apps no background listening, so only while open).
    func updateDirectSharing() {
        let on = isActive && isPaired && !peerCredentials.isEmpty
        if on {
            if peerListener == nil {
                let settings = self.settings
                let listener = PeerListener(me: (settings.deviceId, settings.deviceName, settings.family), directory: Self.receivedFolder,
                                            credentials: { settings.peerCredentials })
                listener.onEvent = { [weak self] event, _ in Task { @MainActor in self?.fileEvent(event) } }
                listener.onItem = { [weak self] item, peer in self?.itemReceived(item, fallbackFrom: peer.name) ?? "Not taken." }
                listener.start()
                peerListener = listener
            }
            let ownId = settings.deviceId
            peerBrowser.onChange = { [weak self] found in
                Task { @MainActor in
                    guard let self else { return }
                    let known = Set(self.peerCredentials.map(\.id))
                    self.directPeers = found.filter { $0.key != ownId && known.contains($0.key) }
                }
            }
            peerBrowser.start()
        } else {
            peerListener?.stop()
            peerListener = nil
            peerBrowser.stop()
            directPeers = [:]
        }
    }

    /// A link or text from the Mac or another device: listed; a web link opens at once while the app is in front.
    /// Returns why it was refused, or nil.
    func itemReceived(_ item: ShareItem, fallbackFrom: String) -> String? {
        if let problem = ShareItems.problem(item) { return problem }
        let from = item.fromName ?? fallbackFrom
        var store = ReceivedShareItems.decode(UserDefaults.standard.data(forKey: "receivedShareItems"))
        let received = ReceivedShareItem(kind: item.kind, text: item.text, title: item.title, from: from, deviceId: item.from)
        store.add(received)
        UserDefaults.standard.set(store.encoded(), forKey: "receivedShareItems")
        receivedItems = store.items
        notifyReceived(from: from, kind: .of(item.kind), name: received.headline, userInfo: [ItemNotifications.itemKey: received.id.uuidString])
        if item.kind == .link, isActive, let url = ShareItems.webURL(item.text) {
            UIApplication.shared.open(url)
            transferStatus = "Opened a link from \(from)"
        } else {
            transferStatus = item.kind == .link ? "Link from \(from)" : "Text from \(from)"
        }
        return nil
    }

    /// Open (web links only) or Copy from the received list.
    func reuse(_ item: ReceivedShareItem) {
        if item.kind == .link, let url = ShareItems.webURL(item.text) { UIApplication.shared.open(url) } else { UIPasteboard.general.string = item.text; transferStatus = "Copied" }
    }

    func removeReceivedItem(_ item: ReceivedShareItem) {
        var store = ReceivedShareItems.decode(UserDefaults.standard.data(forKey: "receivedShareItems"))
        store.remove(id: item.id)
        UserDefaults.standard.set(store.encoded(), forKey: "receivedShareItems")
        receivedItems = store.items
    }

    /// Sends files to a paired device over one direct link.
    func sendDirect(_ urls: [URL], to id: String, securityScoped: Bool) async {
        guard let credential = peerCredentials.first(where: { $0.id == id }), let endpoint = directPeers[id] else {
            transferStatus = "That device is not on the network now."
            return
        }
        transferStatus = "Connecting to \(credential.name)"
        let me = (id: settings.deviceId, name: settings.deviceName)
        let uploader = self.uploader
        let session: PeerSession
        do {
            session = try await PeerSession.connect(to: endpoint, credential: credential, me: me,
                                                    onFrame: { _, frame in _ = uploader.handle(frame) }, onClose: { _ in })
        } catch {
            transferStatus = "Could not reach \(credential.name): \(error.localizedDescription)"
            return
        }
        defer { session.close() }
        for url in urls {
            let scoped = securityScoped && url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let name = url.lastPathComponent
            let started = Date()
            do {
                let ack = try await uploader.send(url, over: session, from: me) { self.transferStatus = "Sending \(name) to \(credential.name) (\($0)%)" }
                guard ack.ok else { transferStatus = ack.error ?? "\(credential.name) did not take \(name)."; return }
                networkLog.info("sent \(name, privacy: .public) directly in \(Date().timeIntervalSince(started), format: .fixed(precision: 2)) s")
                transferStatus = "Sent \(name) to \(credential.name)"
            } catch {
                transferStatus = "Could not send \(name) to \(credential.name): \(error.localizedDescription)"
                return
            }
        }
    }

    #if DEBUG
    /// For tests on real devices, Debug builds only (no effect otherwise): launched with `-sendTestFile <file in Documents>
    /// -sendTestTo <device id, or mac>` (xcrun devicectl device process launch ... -- -sendTestFile ...), the app sends
    /// that file as soon as the target is in Send to (up to 60 s).
    /// `-cleanTestFiles YES` deletes test files (names starting "mh-test-" or "mh-agent-test-", and partial files) from
    /// Documents and Received, and test links and texts (containing "mh-test") from the list.
    func runLaunchSendTest() {
        let args = UserDefaults.standard
        if args.bool(forKey: "cleanTestFiles") {
            for folder in [URL.documentsDirectory, Self.receivedFolder] {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                for name in names where name.hasPrefix("mh-test-") || name.hasPrefix("mh-agent-test-") || name.hasPrefix(".incoming-") {
                    try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
                }
            }
            loadReceived()
            var store = ReceivedShareItems.decode(UserDefaults.standard.data(forKey: "receivedShareItems"))
            for item in store.items where item.text.contains("mh-test") { store.remove(id: item.id) }
            UserDefaults.standard.set(store.encoded(), forKey: "receivedShareItems")
            receivedItems = store.items
        }
        guard let file = args.string(forKey: "sendTestFile"), let to = args.string(forKey: "sendTestTo") else { return }
        let url = URL.documentsDirectory.appendingPathComponent(file)
        Task {
            for _ in 0..<60 {
                if sendTargets.contains(where: { $0.id == to && $0.isAvailable }) {
                    sendTargetId = to
                    networkLog.info("send test: \(file, privacy: .public) to \(to, privacy: .public)")
                    await send(files: [url], securityScoped: false)
                    networkLog.info("send test done: \(self.transferStatus ?? "", privacy: .public)")
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
            transferStatus = "Send test: \(to) was not reachable."
        }
    }
    #endif
}
