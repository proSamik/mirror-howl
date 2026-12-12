import Foundation
import MirrorHowlKit

/// Passes files from one device to another through the Mac (docs/file-sharing.md). A `fileBegin` with `to` set is not
/// saved: its frames go out on the target device's app connection as they arrive, under an id of the Mac's, and the
/// target's `fileAck` goes back to the sender. Nothing touches the disk, so relayed files never show in the Mac's
/// Received list. Reading from the sender pauses while more than 8 MB wait to go out to the target, so a large file
/// streams through with little memory.
///
/// A paired device whose app is not connected is "away": what is sent to it is held (`RelayHolds`) for up to 10
/// minutes and delivered when its app connects. Links and texts wait in memory; a file's sender is told to wait
/// (`fileWait`) and streams the rest once the device is back, so only bytes already on their way are buffered. Senders
/// that did not list `hold` are told no at once, as before.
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
    /// Files, links and texts for away devices.
    private var holds = RelayHolds()
    /// Links and texts passed on and not yet acknowledged, by "target key#relay id": held again if the target leaves
    /// before it answers (its app was suspended).
    private var inFlightItems: [String: RelayHolds.Entry] = [:]
    private var expiryTimer: DispatchSourceTimer?
    /// Something is now held for a device: tell its broadcast extension, if it is sharing (a notification there).
    var onHeld: (@Sendable (_ recipient: String, _ notice: ItemWaiting) -> Void)?

    init() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "mirrorhowl.relay.expiry"))
        timer.schedule(deadline: .now() + 10, repeating: 10)
        timer.setEventHandler { [weak self] in self?.expireHolds() }
        timer.resume()
        expiryTimer = timer
    }

    deinit { expiryTimer?.cancel() }

    private static func key(_ peer: PeerConnection) -> String { peer.id.uuidString }

    /// A device app connected (or was renamed): it can receive relayed files.
    func register(_ peer: PeerConnection, deviceId: String) {
        lock.withLock { apps[deviceId] = (peer, names[deviceId] ?? "Device") }
    }

    /// The paired devices' names. A device no longer in it was forgotten: nothing is held for it any more.
    func setNames(_ new: [String: String]) {
        let (dropped, conns) = lock.withLock { () -> ([RelayHolds.Entry], [String: PeerConnection]) in
            let gone = Set(holds.entries.map(\.recipient)).subtracting(new.keys)
            names = new
            for (id, app) in apps { apps[id] = (app.peer, new[id] ?? app.name) }
            return (gone.flatMap { holds.dropRecipient($0) }, connections)
        }
        for e in dropped { tellSender(e, conns, error: "That device was forgotten on the Mac.") }
    }

    /// Paired devices that are not connected now (what is sent to them is held).
    func isAway(_ deviceId: String) -> Bool { lock.withLock { names[deviceId] != nil && apps[deviceId] == nil } }

    /// The ids of devices that can receive now.
    func receivers() -> [String] { lock.withLock { Array(apps.keys) } }

    /// A connection ended: its relays end too. Targets drop the partial file; senders hear that the target went away.
    func connectionClosed(_ peer: PeerConnection) {
        let key = Self.key(peer)
        var name = "The other device"
        var reheld: [RelayHolds.Entry] = []
        let (dropped, conns): ((sent: [FileRelayTable.Route], receiving: [FileRelayTable.Route]), [String: PeerConnection]) = lock.withLock {
            if let id = peer.deviceId, let app = apps[id], app.peer === peer { name = app.name; apps[id] = nil }
            var d = table.drop(connection: key)
            let c = connections
            // Links and texts it took but did not answer (its app was suspended): held again for when it is back.
            d.receiving.removeAll { r in
                guard let e = inFlightItems.removeValue(forKey: "\(key)#\(r.targetTransferId)"),
                      c[e.sender].map({ $0.features.contains(MirrorProtocol.featureHold) }) ?? true,
                      let again = holds.hold(e.content, for: e.recipient, sender: e.sender, senderTransferId: e.senderTransferId,
                                             senderDeviceId: e.senderDeviceId, senderName: e.senderName) else { return false }
                reheld.append(again)
                return true
            }
            inFlightItems = inFlightItems.filter { !$0.key.hasPrefix(key + "#") }
            _ = holds.dropSender(key) // its held files can't stream any more
            connections[key] = nil
            backlog[key] = nil
            return (d, c)
        }
        for e in reheld {
            conns[e.sender]?.send(.json(.fileWait, FileWait(transferId: e.senderTransferId, waiting: true, message: HoldNotices.heldItem(name)), channel: .file))
            onHeld?(e.recipient, ItemWaiting(fromName: e.senderName, kind: e.kind, name: e.title))
            networkLog.info("holding a \(e.kind.rawValue, privacy: .public) for \(name, privacy: .public): it went away before answering")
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
                if to != peer.deviceId { hold(.file(begin), for: to, transferId: begin.transferId, from: peer) } else { refuse(begin.transferId, to: to, from: peer) }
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
                if to != peer.deviceId { hold(.item(item), for: to, transferId: item.itemId, from: peer) } else { refuse(item.itemId, to: to, from: peer) }
                return true
            }
            guard target.peer.features.contains(MirrorProtocol.featureItems) else {
                peer.send(.json(.fileAck, FileAck(transferId: item.itemId, ok: false,
                                                  error: "Update Mirror Howl on \(target.name) to receive links and text."), channel: .file))
                return true
            }
            let entry = RelayHolds.Entry(id: 0, recipient: to, sender: key, senderTransferId: item.itemId, senderDeviceId: peer.deviceId,
                                         senderName: senderName, heldAt: Date(), content: .item(item))
            lock.withLock { connections[key] = peer }
            pass(item, entry, to: target.peer)
            networkLog.info("relaying a \(item.kind.rawValue, privacy: .public) from \(senderName, privacy: .public) to \(target.name, privacy: .public)")
            return true
        case .fileChunk:
            guard let (id, data) = try? FileChunk.parse(frame.payload) else { return false }
            // Bytes sent before the sender saw `fileWait`: kept for when the device is back (bounded).
            switch lock.withLock({ holds.chunk(sender: key, transferId: id, data: data) }) {
            case .held: return true
            case .overLimit: peer.pauseReading(); return true
            case .notHeld: break
            }
            guard let (route, target) = lock.withLock({ () -> (FileRelayTable.Route, PeerConnection)? in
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
            guard let end = try? frame.decodeJSON(FileEnd.self) else { return false }
            if frame.type == .fileEnd, lock.withLock({ holds.end(sender: key, transferId: end.transferId) }) { return true }
            if frame.type == .fileCancel, lock.withLock({ holds.cancel(sender: key, transferId: end.transferId) }) != nil {
                peer.resumeReading()
                return true
            }
            guard let (route, target) = lock.withLock({ () -> (FileRelayTable.Route, PeerConnection)? in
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
                      inFlightItems["\(key)#\(ack.transferId)"] = nil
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

    // MARK: Waiting for a device

    /// A file, link or text for a paired device that is not connected: held when the sender understands waiting and
    /// the Mac has room, else refused at once.
    private func hold(_ content: RelayHolds.Content, for to: String, transferId: UInt32, from peer: PeerConnection) {
        let key = Self.key(peer)
        let entry: RelayHolds.Entry? = lock.withLock {
            let senderName = peer.deviceId.flatMap { names[$0] } ?? "Device"
            guard names[to] != nil, peer.features.contains(MirrorProtocol.featureHold) else { return nil }
            guard let e = holds.hold(content, for: to, sender: key, senderTransferId: transferId, senderDeviceId: peer.deviceId,
                                     senderName: senderName) else { return nil }
            connections[key] = peer
            return e
        }
        guard let entry else { return refuse(transferId, to: to, from: peer) }
        let name = lock.withLock { names[to] } ?? "That device"
        let message = entry.isFile ? HoldNotices.waiting(name) : HoldNotices.heldItem(name)
        peer.send(.json(.fileWait, FileWait(transferId: transferId, waiting: true, message: message), channel: .file))
        onHeld?(to, ItemWaiting(fromName: entry.senderName, kind: entry.kind, name: entry.title))
        networkLog.info("holding a \(entry.kind.rawValue, privacy: .public) from \(entry.senderName, privacy: .public) for \(name, privacy: .public) until its app connects")
    }

    /// No: the device is not paired, the sender can't wait, or the Mac holds as much as it may.
    private func refuse(_ transferId: UInt32, to: String, from peer: PeerConnection) {
        let name = lock.withLock { names[to] }
        let error = name.map(HoldNotices.notOpen) ?? "That device is not connected to the Mac any more."
        peer.send(.json(.fileAck, FileAck(transferId: transferId, ok: false, error: error), channel: .file))
    }

    /// Passes a link or text on to a connected device, and remembers it until the device answers.
    private func pass(_ item: ShareItem, _ entry: RelayHolds.Entry, to target: PeerConnection) {
        let targetKey = Self.key(target)
        let tid = lock.withLock { () -> UInt32 in
            connections[targetKey] = target
            let tid = table.open(sender: entry.sender, transferId: entry.senderTransferId, target: targetKey, name: item.kind.rawValue)
            inFlightItems["\(targetKey)#\(tid)"] = entry
            return tid
        }
        var forwarded = item
        forwarded.itemId = tid
        forwarded.to = nil
        forwarded.from = entry.senderDeviceId
        forwarded.fromName = entry.senderName
        target.send(.json(.shareItem, forwarded, channel: .file))
        networkLog.info("relaying a \(item.kind.rawValue, privacy: .public) from \(entry.senderName, privacy: .public)")
    }

    /// The device's app connected (after `authResult`): everything held for it goes out now, oldest first. A file goes
    /// on only while its sender is still connected (the sender was waiting with the rest of it).
    func releaseHeld(for deviceId: String) {
        let (entries, target, conns) = lock.withLock { () -> ([RelayHolds.Entry], PeerConnection?, [String: PeerConnection]) in
            guard let app = apps[deviceId] else { return ([], nil, connections) }
            return (holds.release(deviceId), app.peer, connections)
        }
        guard let target, !entries.isEmpty else { return }
        networkLog.info("delivering \(entries.count) held item(s) to \(deviceId, privacy: .public)")
        let targetKey = Self.key(target)
        for e in entries {
            switch e.content {
            case .item(let item):
                guard target.features.contains(MirrorProtocol.featureItems) else {
                    let name = lock.withLock { names[deviceId] } ?? "the other device"
                    tellSender(e, conns, error: "Update Mirror Howl on \(name) to receive links and text.")
                    continue
                }
                pass(item, e, to: target)
            case .file(let begin):
                guard let sender = conns[e.sender] else { continue }
                let tid = lock.withLock { () -> UInt32 in
                    connections[targetKey] = target
                    return table.open(sender: e.sender, transferId: e.senderTransferId, target: targetKey, name: begin.name)
                }
                target.send(.json(.fileBegin, FileBegin(transferId: tid, name: begin.name, size: begin.size, contentType: begin.contentType,
                                                        from: e.senderDeviceId, fromName: e.senderName), channel: .file))
                for chunk in e.chunks { target.send(FileChunk.frame(transferId: tid, data: chunk)) }
                if e.ended { target.send(.json(.fileEnd, FileEnd(transferId: tid), channel: .file)) }
                sender.send(.json(.fileWait, FileWait(transferId: e.senderTransferId, waiting: false), channel: .file))
                sender.resumeReading()
                networkLog.info("relaying held \(begin.name, privacy: .public) from \(e.senderName, privacy: .public)")
            }
        }
    }

    /// Held for 10 minutes and the device did not come back: dropped, and the sender (if still connected) told.
    private func expireHolds() {
        let (expired, conns, names) = lock.withLock { (holds.expire(), connections, self.names) }
        for e in expired {
            tellSender(e, conns, error: HoldNotices.notOpen(names[e.recipient] ?? "That device"))
            networkLog.info("dropped a held \(e.kind.rawValue, privacy: .public): its device did not open Mirror Howl in time")
        }
    }

    private func tellSender(_ e: RelayHolds.Entry, _ conns: [String: PeerConnection], error: String) {
        guard let sender = conns[e.sender] else { return }
        sender.send(.json(.fileAck, FileAck(transferId: e.senderTransferId, ok: false, error: error), channel: .file))
        if e.isFile { sender.resumeReading() }
    }
}
