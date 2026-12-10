import Foundation
import Network
import MirrorHowlKit

// Pairing by approval on the device (docs/protocol.md, "Pairing by approval"): while the app is open and not paired it
// advertises itself, so a Mac can list it as available and invite it; the user allows the invite here.

/// A Mac asking to pair: both screens show `number`.
struct IncomingInvite: Identifiable {
    let id = UUID()
    let invite: PairInvite
    let number: String
    let conn: FrameConnection
}

/// The `_mirrorhowl-dev._tcp` advert (id, name, family, model, protocol version) and its listener for invites.
final class DeviceAdvertiser: @unchecked Sendable {
    private var listener: NWListener?

    func start(name: String, txt: [String: String], onInvite: @escaping @Sendable (FrameConnection) -> Void) {
        stop()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        guard let listener = try? NWListener(using: params) else { return }
        var record = NWTXTRecord()
        for (key, value) in txt { record[key] = value }
        listener.service = NWListener.Service(name: name, type: ApprovalPairing.deviceServiceType, txtRecord: record)
        listener.newConnectionHandler = { onInvite(FrameConnection($0)) }
        listener.stateUpdateHandler = { state in
            if case .failed(let e) = state { networkLog.error("advert: \(e.localizedDescription, privacy: .public)") }
        }
        listener.start(queue: .main)
        self.listener = listener
        networkLog.info("advertising this device to Macs (not paired)")
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}

extension PadModel {
    /// Advertise while not paired; stop once paired.
    func updateAdvert() {
        guard !isPaired else { advertiser.stop(); return }
        let txt = ApprovalPairing.advertTXT(deviceId: settings.deviceId, name: settings.deviceName, family: settings.family, model: settings.deviceModel)
        advertiser.start(name: settings.deviceName, txt: txt) { [weak self] conn in
            Task { @MainActor in self?.accept(conn) }
        }
    }

    private func accept(_ conn: FrameConnection) {
        let nonce = ApprovalPairing.makeNonce()
        conn.onFrame = { [weak self] frame in Task { @MainActor in self?.inviteFrame(frame, conn: conn, nonce: nonce) } }
        conn.onClose = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.incomingInvite?.conn === conn { self.incomingInvite = nil }
                if self.acceptedInvite?.conn === conn { self.acceptedInvite = nil }
            }
        }
        conn.start()
        // An invite never stays open longer than the prompt.
        DispatchQueue.main.asyncAfter(deadline: .now() + ApprovalPairing.timeout + 10) { conn.close() }
    }

    private func inviteFrame(_ frame: Frame, conn: FrameConnection, nonce: String) {
        switch frame.type {
        case .pairInvite:
            // One prompt at a time, only while not paired and not pairing from here.
            guard !isPaired, !isPairing, incomingInvite == nil, acceptedInvite == nil,
                  let invite = try? frame.decodeJSON(PairInvite.self), invite.protocolVersion == MirrorProtocol.version,
                  let number = ApprovalPairing.comparisonNumber(deviceNonce: nonce, macNonce: invite.nonce) else {
                conn.sendAndClose(.json(.pairDecision, PairDecision(allow: false)))
                return
            }
            conn.send(.json(.pairChallenge, PairChallenge(nonce: nonce)))
            incomingInvite = IncomingInvite(invite: invite, number: number, conn: conn)
        case .pairResult:
            guard let accepted = acceptedInvite, accepted.conn === conn else { return }
            acceptedInvite = nil
            conn.close()
            let result = try? frame.decodeJSON(PairResult.self)
            guard let result, result.ok, let token = result.token, !token.isEmpty else {
                pairingError = result?.error ?? "Pairing failed."
                return
            }
            storePairing(token: token, serviceName: accepted.invite.serviceName, macName: result.macName ?? accepted.invite.macName, remote: nil)
            connect()
        case .goodbye:
            // The Mac's user clicked Cancel.
            if incomingInvite?.conn === conn { incomingInvite = nil }
            conn.close()
        default:
            break
        }
    }

    /// Allow or Don't Allow in the prompt. Allowing tells the Mac who this device is; the Mac answers with the token.
    func answerInvite(allow: Bool) {
        guard let invite = incomingInvite else { return }
        incomingInvite = nil
        guard allow else {
            invite.conn.sendAndClose(.json(.pairDecision, PairDecision(allow: false)))
            return
        }
        acceptedInvite = invite
        invite.conn.send(.json(.pairDecision, PairDecision(allow: true, deviceId: settings.deviceId, deviceName: settings.deviceName,
                                                           deviceFamily: settings.family.rawValue, model: settings.deviceModel)))
    }
}
