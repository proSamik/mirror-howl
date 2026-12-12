import Foundation
import MirrorHowlKit

/// Passes files from one device to another through the Mac (docs/file-sharing.md). A `fileBegin` with `to` set is not
/// saved: its frames go out on the target device's app connection as they arrive, under an id of the Mac's, and the
/// target's `fileAck` goes back to the sender. Nothing touches the disk, so relayed files never show in the Mac's
/// Received list. Reading from the sender pauses while more than 8 MB wait to go out to the target, so a large file
/// streams through with little memory.
///
/// Called on the peers' queues (frames) and the main actor (connections coming and going); state is behind a lock.
final class FileRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var table = FileRelayTable()
    /// Device id → its app connection and name, for devices that can receive.
    private var apps: [String: (peer: PeerConnection, name: String)] = [:]
    /// Display names of paired devices (the Mac's names, as in its device list).
    private var names: [String: String] = [:]
    /// Every connection taking part in a relay, by `PeerConnection.id`.
    private var connections: [String: PeerConnection] = [:]
    /// Bytes handed to a target's connection and not yet sent, per sending connection.
    private var backlog: [String: Int] = [:]
    private let pauseAbove = 8 * 1024 * 1024
    private let resumeBelow = 2 * 1024 * 1024

    private static func key(_ peer: PeerConnection) -> String { peer.id.uuidString }

    /// A device app connected (or was renamed): it can receive relayed files.
    func register(_ peer: PeerConnection, deviceId: String) {
        lock.withLock { apps[deviceId] = (peer, names[deviceId] ?? "Device") }
    }

    func setNames(_ new: [String: String]) {
        lock.withLock {
            names = new
            for (id, app) in apps { apps[id] = (app.peer, new[id] ?? app.name) }
        }
    }

    /// The ids of devices that can receive now.
    func receivers() -> [String] { lock.withLock { Array(apps.keys) } }

    /// A connection ended: its relays end too. Targets drop the partial file; senders hear that the target went away.
    func connectionClosed(_ peer: PeerConnection) {
        let key = Self.key(peer)
        var name = "The other device"
        let (dropped, conns): ((sent: [FileRelayTable.Route], receiving: [FileRelayTable.Route]), [String: PeerConnection]) = lock.withLock {
            if let id = peer.deviceId, let app = apps[id], app.peer === peer { name = app.name; apps[id] = nil }
            let d = table.drop(connection: key)
            let c = connections
            connections[key] = nil
            backlog[key] = nil
            return (d, c)
        }
        for r in dropped.sent {
            conns[r.target]?.send(.json(.fileCancel, FileEnd(transferId: r.targetTransferId), channel: .file))
            networkLog.info("relay of \(r.name, privacy: .public) cancelled: the sender went away")
        }
        for r in dropped.receiving {
            guard let sender = conns[r.sender] else { continue }
            sender.send(.json(.fileAck, FileAck(transferId: r.senderTransferId, ok: false,
                                                error: "\(name) went away before \(r.name) arrived."), channel: .file))
            sender.resumeReading()
            networkLog.info("relay of \(r.name, privacy: .public) failed: the target went away")
        }
    }

    /// Handles a file frame when it belongs to a relay. False: not relayed, the Mac handles it as before.
    func handle(_ frame: Frame, from peer: PeerConnection) -> Bool {
        let key = Self.key(peer)
        let senderName = lock.withLock { peer.deviceId.flatMap { names[$0] } } ?? "Device"
        switch frame.type {
        case .fileBegin:
            guard let begin = try? frame.decodeJSON(FileBegin.self), let to = begin.to else { return false }
            let target: (peer: PeerConnection, name: String)? = lock.withLock { apps[to] }
            guard let target, to != peer.deviceId else {
                peer.send(.json(.fileAck, FileAck(transferId: begin.transferId, ok: false,
                                                  error: "That device is not connected to the Mac any more."), channel: .file))
                return true
            }
            let tid = lock.withLock { () -> UInt32 in
                connections[key] = peer
                connections[Self.key(target.peer)] = target.peer
                return table.open(sender: key, transferId: begin.transferId, target: Self.key(target.peer), name: begin.name)
            }
            let forwarded = FileBegin(transferId: tid, name: begin.name, size: begin.size, contentType: begin.contentType,
                                      from: peer.deviceId, fromName: senderName)
            target.peer.send(.json(.fileBegin, forwarded, channel: .file))
            networkLog.info("relaying \(begin.name, privacy: .public) (\(begin.size) bytes) from \(senderName, privacy: .public) to \(target.name, privacy: .public)")
            return true
        case .shareItem:
            guard let item = try? frame.decodeJSON(ShareItem.self), let to = item.to else { return false }
            let target: (peer: PeerConnection, name: String)? = lock.withLock { apps[to] }
            guard let target, to != peer.deviceId else {
                peer.send(.json(.fileAck, FileAck(transferId: item.itemId, ok: false, error: "That device is not connected to the Mac any more."), channel: .file))
                return true
            }
            guard target.peer.features.contains(MirrorProtocol.featureItems) else {
                peer.send(.json(.fileAck, FileAck(transferId: item.itemId, ok: false,
                                                  error: "Update Mirror Howl on \(target.name) to receive links and text."), channel: .file))
                return true
            }
            let tid = lock.withLock { () -> UInt32 in
                connections[key] = peer
                connections[Self.key(target.peer)] = target.peer
                return table.open(sender: key, transferId: item.itemId, target: Self.key(target.peer), name: item.kind.rawValue)
            }
            var forwarded = item
            forwarded.itemId = tid
            forwarded.to = nil
            forwarded.from = peer.deviceId
            forwarded.fromName = senderName
            target.peer.send(.json(.shareItem, forwarded, channel: .file))
            networkLog.info("relaying a \(item.kind.rawValue, privacy: .public) from \(senderName, privacy: .public) to \(target.name, privacy: .public)")
            return true
        case .fileChunk:
            guard let (id, data) = try? FileChunk.parse(frame.payload),
                  let (route, target) = lock.withLock({ () -> (FileRelayTable.Route, PeerConnection)? in
                      guard let r = table.route(sender: key, transferId: id), let t = connections[r.target] else { return nil }
                      return (r, t)
                  }) else { return false }
            let size = data.count
            let pause = lock.withLock { () -> Bool in
                backlog[key, default: 0] += size
                return backlog[key, default: 0] > pauseAbove
            }
            if pause { peer.pauseReading() }
            target.send(FileChunk.frame(transferId: route.targetTransferId, data: data)) { [weak self, weak peer] in
                guard let self else { return }
                let resume = self.lock.withLock { () -> Bool in
                    guard let left = self.backlog[key] else { return true }
                    self.backlog[key] = left - size
                    return left - size < self.resumeBelow
                }
                if resume { peer?.resumeReading() }
            }
            return true
        case .fileEnd, .fileCancel:
            guard let end = try? frame.decodeJSON(FileEnd.self),
                  let (route, target) = lock.withLock({ () -> (FileRelayTable.Route, PeerConnection)? in
                      guard let r = table.route(sender: key, transferId: end.transferId), let t = connections[r.target] else { return nil }
                      if frame.type == .fileCancel { table.close(r) }
                      return (r, t)
                  }) else { return false }
            target.send(.json(frame.type, FileEnd(transferId: route.targetTransferId), channel: .file))
            return true
        case .fileAck:
            guard let ack = try? frame.decodeJSON(FileAck.self),
                  let (route, sender) = lock.withLock({ () -> (FileRelayTable.Route, PeerConnection?)? in
                      guard let r = table.route(target: key, transferId: ack.transferId) else { return nil }
                      table.close(r)
                      return (r, connections[r.sender])
                  }) else { return false }
            var back = ack
            back.transferId = route.senderTransferId
            sender?.send(.json(.fileAck, back, channel: .file))
            networkLog.info("relay of \(route.name, privacy: .public): \(ack.ok ? "delivered" : (ack.error ?? "failed"), privacy: .public)")
            return true
        default:
            return false
        }
    }
}
