import CryptoKit
import Foundation
import Network
import os
import MirrorKit

/// Receives video over UDP (the real-time path), next to each device's TCP control connection.
///
/// Each authenticated connection gets a session: an id and a key derived from its pairing token and a random salt,
/// sent to the device in `udpOffer` over TCP. Datagrams not signed with the session's key are dropped. Frames are put
/// back together per channel; a lost frame is never waited for: the Mac drops until the next keyframe and asks for one
/// over TCP (at most every 300 ms). Every second it tells the device the loss, which drives its bit rate.
final class UDPVideoServer: @unchecked Sendable {
    private final class Session {
        let id: UInt32
        let key: SymmetricKey
        weak var peer: PeerConnection?
        var reassemblers: [UInt8: UDPReassembler] = [:]
        var announced = false
        init(id: UInt32, key: SymmetricKey, peer: PeerConnection) { self.id = id; self.key = key; self.peer = peer }
    }

    private let queue = DispatchQueue(label: "devicemirroring.udp", qos: .userInteractive)
    private var listener: NWListener?
    private var timer: DispatchSourceTimer?
    private var ticks = 0
    // Only on `queue`.
    private var sessions: [UInt32: Session] = [:]
    private var parsers: [UInt8: FrameParser] = [:]
    private let lock = NSLock()
    private var _port: UInt16?

    var port: UInt16? { lock.withLock { _port } }

    func start() throws {
        let params = NWParameters.udp
        params.serviceClass = .interactiveVideo
        params.includePeerToPeer = true // the same peer-to-peer path as the control connection
        let listener = try NWListener(using: params)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                let port = listener.port?.rawValue
                self?.lock.withLock { self?._port = port }
                networkLog.info("UDP video listening on port \(port ?? 0)")
            case .failed(let e):
                networkLog.error("UDP video listener: \(e.localizedDescription, privacy: .public); video stays on TCP")
                self?.lock.withLock { self?._port = nil }
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] flow in
            guard let self else { flow.cancel(); return }
            flow.start(queue: self.queue)
            self.receive(flow)
        }
        listener.start(queue: queue)
        self.listener = listener
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.01, repeating: 0.01)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    /// A new session for an authenticated connection; nil when UDP is not listening (video stays on TCP).
    func offer(for peer: PeerConnection, token: String, deviceId: String, role: PeerRole) -> UDPOffer? {
        guard let port else { return nil }
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let key = UDPVideo.key(token: token, salt: salt, deviceId: deviceId, role: role.rawValue)
        // Never waits for the UDP queue (called on the main actor). A clash of random 32-bit ids is negligible.
        let id = UInt32.random(in: 1...UInt32.max)
        queue.async { self.sessions[id] = Session(id: id, key: key, peer: peer) }
        return UDPOffer(port: port, salt: salt.base64EncodedString(), sessionId: id)
    }

    func remove(peer: PeerConnection) {
        queue.async { self.sessions = self.sessions.filter { $0.value.peer != nil && $0.value.peer !== peer } }
    }

    private func receive(_ flow: NWConnection) {
        flow.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data { self.handle(data) }
            if error == nil { self.receive(flow) } else { flow.cancel() }
        }
    }

    private func handle(_ datagram: Data) {
        guard let id = UDPPacket.sessionId(of: datagram), let session = sessions[id], let peer = session.peer,
              let packet = UDPPacket.open(datagram, key: session.key) else { return } // not ours or not signed: dropped
        if !session.announced {
            session.announced = true
            networkLog.info("UDP video from \(peer.remoteHost ?? "?", privacy: .public) gets through; using it")
            peer.send(Frame(type: .udpReady))
        }
        guard !packet.probe else { return }
        var r = session.reassemblers[packet.channel] ?? UDPReassembler()
        let events = r.add(packet, now: MonoClock.nowMicros())
        session.reassemblers[packet.channel] = r
        deliver(events, channel: packet.channel, peer: peer)
    }

    private func deliver(_ events: [UDPReassembler.Event], channel: UInt8, peer: PeerConnection) {
        guard let ch = Channel(rawValue: channel) else { return }
        for event in events {
            switch event {
            case .lost:
                peer.requestKeyframe(channel: ch, minInterval: 0.3)
            case .frame(let bytes, _):
                var parser = FrameParser()
                guard let frame = (try? parser.append(bytes))?.first, frame.channel == ch, let decoder = peer.decoder(for: ch) else { continue }
                peer.noteUDPVideo(channel: ch)
                switch frame.type {
                case .videoConfig:
                    if let config = try? VideoConfig(decoding: frame.payload) { decoder.configure(config) }
                case .videoFrame:
                    if let video = try? VideoFrame(decoding: frame.payload), !decoder.decode(video) { peer.requestKeyframe(channel: ch, minInterval: 0.3) }
                default:
                    break
                }
            }
        }
    }

    /// Every 10 ms: frames past their deadline are lost. Every second: loss feedback to each device.
    private func tick() {
        let now = MonoClock.nowMicros()
        ticks += 1
        let feedback = ticks % 100 == 0
        for session in sessions.values {
            guard let peer = session.peer else { continue }
            for (channel, var r) in session.reassemblers {
                let events = r.tick(now: now)
                var stats: (lossPercent: Double, received: Int)?
                if feedback { stats = r.takeStats() }
                session.reassemblers[channel] = r
                deliver(events, channel: channel, peer: peer)
                if let stats {
                    peer.noteUDPLoss(channel: channel, percent: stats.lossPercent)
                    peer.send(.json(.videoFeedback, VideoFeedback(channel: channel, lossPercent: stats.lossPercent, received: stats.received)))
                    if stats.lossPercent > 2 {
                        networkLog.info("UDP loss \(String(format: "%.1f", stats.lossPercent), privacy: .public)% on channel \(channel)")
                    }
                }
            }
        }
        if feedback { sessions = sessions.filter { $0.value.peer != nil } }
    }

    func stop() {
        timer?.cancel(); timer = nil
        listener?.cancel(); listener = nil
    }
}
