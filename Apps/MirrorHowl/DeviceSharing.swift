import Foundation
import Network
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
}
