import AppKit
import Foundation
import Network
import MirrorHowlKit

// Pairing by approval on the Mac (docs/protocol.md, "Pairing by approval"): a device that picked this Mac waits for
// Allow here, and this Mac can invite a device listed as available, which the device's user then allows.

/// A device that picked this Mac: the user allows it or not, after checking both screens show `number`.
struct IncomingApproval: Identifiable {
    let id = UUID()
    let request: PairApprovalRequest
    let number: String
    let peer: PeerConnection

    var family: DeviceFamily? { request.deviceFamily.flatMap(DeviceFamily.init(rawValue:)) }
}

/// An invite this Mac sent to an available device.
enum OutgoingInvite: Equatable {
    case connecting
    /// The device shows the prompt; both screens show this number.
    case waiting(number: String)
    case failed(String)
}

/// Lists devices advertising `_mirrorhowl-dev._tcp`: the device app is open and not paired yet.
final class AvailableBrowser: @unchecked Sendable {
    private var browser: NWBrowser?

    func start(_ onChange: @escaping @MainActor ([(AvailableDevice, NWEndpoint)]) -> Void) {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: ApprovalPairing.deviceServiceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { results, _ in
            let found = results.compactMap { r -> (AvailableDevice, NWEndpoint)? in
                guard case .service(let name, _, _, _) = r.endpoint, case .bonjour(let txt) = r.metadata,
                      let device = AvailableDevice(serviceName: name, txt: txt.dictionary) else { return nil }
                return (device, r.endpoint)
            }
            MainActor.assumeIsolated { onChange(found) } // the browser runs on the main queue
        }
        b.start(queue: .main)
        browser = b
    }
}

extension MacModel {
    /// Available devices that are not paired with this Mac.
    var availableUnpaired: [AvailableDevice] {
        let paired = Set(pairedDevices.map(\.deviceId))
        return available.filter { !paired.contains($0.id) }
    }

    func startBrowsingAvailable() {
        availableBrowser.start { [weak self] found in
            guard let self else { return }
            self.available = found.map(\.0).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            self.availableEndpoints = Dictionary(found.map { ($0.0.id, $0.1) }, uniquingKeysWith: { a, _ in a })
        }
    }

    // MARK: A device asks

    func approvalRequested(_ request: PairApprovalRequest, from peer: PeerConnection) {
        func refuse(_ reason: String) {
            networkLog.error("approval pairing refused for \(request.deviceName, privacy: .public): \(reason, privacy: .public)")
            peer.sendAndClose(.json(.pairResult, PairResult(ok: false, error: reason)))
        }
        guard request.protocolVersion == MirrorProtocol.version else {
            return refuse("This app on the device speaks protocol \(request.protocolVersion), the Mac speaks \(MirrorProtocol.version). Update both apps.")
        }
        guard incomingApproval == nil else { return refuse("This Mac is answering another pairing request. Try again in a minute.") }
        // Like the 5 wrong codes: nobody nearby can flood the Mac with prompts.
        guard approvalGate.admit() else { return refuse("Too many pairing requests. Try again in a few minutes.") }
        let macNonce = ApprovalPairing.makeNonce()
        guard let number = ApprovalPairing.comparisonNumber(deviceNonce: request.nonce, macNonce: macNonce) else {
            return refuse("The pairing request was not valid. Update Mirror Howl on the device.")
        }
        peer.send(.json(.pairChallenge, PairChallenge(nonce: macNonce)))
        let approval = IncomingApproval(request: request, number: number, peer: peer)
        incomingApproval = approval
        NSApp.requestUserAttention(.informationalRequest)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(ApprovalPairing.timeout))
            self.answer(approval, allow: false, reason: "The Mac did not answer in time. Try again.")
        }
    }

    /// Allow or Don't Allow (or the timeout) for a device that asked.
    func answer(_ approval: IncomingApproval, allow: Bool, reason: String? = nil) {
        guard incomingApproval?.id == approval.id else { return }
        incomingApproval = nil
        let r = approval.request
        guard allow else {
            approval.peer.sendAndClose(.json(.pairResult, PairResult(ok: false, error: reason ?? "\(Self.macName) did not allow pairing.")))
            return
        }
        rememberFamily(r.deviceFamily, of: r.deviceId)
        completePairing(pairing.approve(deviceId: r.deviceId, name: r.deviceName), over: approval.peer)
    }

    // MARK: This Mac invites

    func invite(_ device: AvailableDevice) {
        guard let endpoint = availableEndpoints[device.id], inviteConnections[device.id] == nil else { return }
        let id = device.id
        let nonce = ApprovalPairing.makeNonce()
        let invite = PairInvite(macName: Self.macName, serviceName: Self.macName, nonce: nonce)
        let conn = FrameConnection(to: endpoint)
        invites[id] = .connecting
        inviteConnections[id] = conn
        conn.onReady = { conn.send(.json(.pairInvite, invite)) }
        conn.onFrame = { [weak self] frame in Task { @MainActor in self?.inviteFrame(frame, device: device, macNonce: nonce, conn: conn) } }
        conn.onClose = { [weak self] in Task { @MainActor in self?.inviteClosed(id, conn: conn) } }
        conn.start()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(ApprovalPairing.timeout + 5))
            guard self.inviteConnections[id] === conn else { return }
            self.invites[id] = .failed("\(device.name) did not answer.")
            conn.close()
        }
    }

    func cancelInvite(_ id: String) {
        inviteConnections[id]?.sendAndClose(.json(.goodbye, Goodbye(reason: "\(Self.macName) stopped pairing.")))
        inviteConnections[id] = nil
        invites[id] = nil
    }

    private func inviteFrame(_ frame: Frame, device: AvailableDevice, macNonce: String, conn: FrameConnection) {
        guard inviteConnections[device.id] === conn else { return }
        switch frame.type {
        case .pairChallenge:
            guard let challenge = try? frame.decodeJSON(PairChallenge.self),
                  let number = ApprovalPairing.comparisonNumber(deviceNonce: challenge.nonce, macNonce: macNonce) else { conn.close(); return }
            invites[device.id] = .waiting(number: number)
        case .pairDecision:
            guard let decision = try? frame.decodeJSON(PairDecision.self), decision.allow else {
                inviteConnections[device.id] = nil
                invites[device.id] = .failed("\(device.name) did not allow pairing.")
                conn.close()
                return
            }
            let deviceId = decision.deviceId ?? device.id
            rememberFamily(decision.deviceFamily ?? device.family?.rawValue, of: deviceId)
            let paired = pairing.approve(deviceId: deviceId, name: decision.deviceName ?? device.name)
            savePairing()
            notePaired(paired)
            networkLog.info("paired \(paired.name, privacy: .public) by invite")
            // The device then connects to this Mac by itself, with a hello.
            inviteConnections[device.id] = nil
            invites[device.id] = nil
            conn.sendAndClose(.json(.pairResult, PairResult(ok: true, token: paired.token, macName: Self.macName)))
        default:
            break
        }
    }

    private func inviteClosed(_ id: String, conn: FrameConnection) {
        guard inviteConnections[id] === conn else { return }
        inviteConnections[id] = nil
        if case .failed = invites[id] { return }
        invites[id] = .failed("Pairing stopped on the device.")
    }

    private func rememberFamily(_ family: String?, of id: String) {
        if let family, DeviceFamily(rawValue: family) != nil { UserDefaults.standard.set(family, forKey: Self.familyKey(id)) }
    }
}
