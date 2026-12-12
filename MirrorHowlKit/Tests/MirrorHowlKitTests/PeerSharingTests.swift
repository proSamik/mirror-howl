import CryptoKit
import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Device-to-device sharing: relay, credentials, direct links")
struct PeerSharingTests {
    private let master = Data(repeating: 9, count: 32)
    private func device(_ id: String, token: String = "t") -> PairedDevice { PairedDevice(deviceId: id, name: id, token: "\(token)-\(id)") }

    // MARK: Credentials

    @Test func pairSecretIsTheSameFromBothSides() {
        let a = device("A"), b = device("B")
        #expect(PeerSecrets.secret(master: master, a, b) == PeerSecrets.secret(master: master, b, a))
        #expect(PeerSecrets.secret(master: master, a, b).count == 32)
    }

    @Test func pairSecretDiffersPerPairAndChangesWhenADeviceIsPairedAgain() {
        let a = device("A"), b = device("B"), c = device("C")
        let ab = PeerSecrets.secret(master: master, a, b)
        #expect(ab != PeerSecrets.secret(master: master, a, c))
        #expect(ab != PeerSecrets.secret(master: master, device("A", token: "new"), b))
        #expect(ab != PeerSecrets.secret(master: Data(repeating: 1, count: 32), a, b))
    }

    @Test func credentialsListEveryOtherPairedDeviceAndMatchAcrossThePair() {
        let devices = [device("A"), device("B"), device("C")]
        let forA = PeerSecrets.credentials(for: devices[0], among: devices, master: master, name: { $0.deviceId }, family: { _ in .ipad })
        let forB = PeerSecrets.credentials(for: devices[1], among: devices, master: master, name: { $0.deviceId }, family: { _ in .android })
        #expect(forA.peers.map(\.id) == ["B", "C"])
        #expect(forA.peers.first { $0.id == "B" }?.secret == forB.peers.first { $0.id == "A" }?.secret)
        #expect(forA.peers.allSatisfy { $0.secretData?.count == 32 })
    }

    @Test func forgettingADeviceDropsItFromEveryoneElsesList() {
        var book = PairingBook(devices: [device("A"), device("B"), device("C")])
        book.forget(deviceId: "C")
        let forA = PeerSecrets.credentials(for: book.devices[0], among: book.devices, master: master, name: { $0.name }, family: { _ in .ipad })
        #expect(forA.peers.map(\.id) == ["B"])
    }

    @Test func credentialsRoundTripForStorage() {
        let c = PeerCredentials(peers: [PeerCredential(id: "B", name: "realme", family: .android, secret: Data(repeating: 3, count: 32).base64EncodedString())])
        #expect(PeerCredentials.decode(c.encoded()) == c)
        #expect(PeerCredentials.decode(nil).peers.isEmpty)
        #expect(PeerCredential(id: "x", name: "x", family: .ipad, secret: "short").secretData == nil)
    }

    // MARK: Handshake and sealing (the same vectors are in Android's PeerLinkTest)

    private let secret = Data(repeating: 7, count: 32)
    private let ni = Data(repeating: 1, count: 16), nr = Data(repeating: 2, count: 16)

    @Test func proofsMatchTheSharedVectors() {
        let reply = PeerHandshake.replyProof(secret: secret, initiator: "A", responder: "B", initiatorNonce: ni, responderNonce: nr)
        let auth = PeerHandshake.authProof(secret: secret, initiator: "A", responder: "B", initiatorNonce: ni, responderNonce: nr)
        #expect(reply.base64EncodedString() == "QCNtN04FephmTgW/+mjlmgxiq/ZTuMExNmKTzgEoLcw=")
        #expect(auth.base64EncodedString() == "2pBEJX9hxA+MPpGf4CkZptVHVOPDLkE0BiVEn76IBRE=")
        #expect(PeerHandshake.matches(reply, reply))
        #expect(!PeerHandshake.matches(auth, reply))
        #expect(!PeerHandshake.matches(nil, reply))
        #expect(!PeerHandshake.matches(reply.prefix(16), reply))
    }

    @Test func aWrongSecretGivesAnotherProof() {
        let right = PeerHandshake.replyProof(secret: secret, initiator: "A", responder: "B", initiatorNonce: ni, responderNonce: nr)
        let wrong = PeerHandshake.replyProof(secret: Data(repeating: 8, count: 32), initiator: "A", responder: "B", initiatorNonce: ni, responderNonce: nr)
        let swapped = PeerHandshake.replyProof(secret: secret, initiator: "B", responder: "A", initiatorNonce: ni, responderNonce: nr)
        #expect(right != wrong && right != swapped)
    }

    @Test func sealedFramesMatchTheSharedVectorsAndOpenInOrder() throws {
        let keys = PeerHandshake.sessionKeys(secret: secret, initiator: "A", responder: "B", initiatorNonce: ni, responderNonce: nr)
        #expect(keys.initiatorToResponder.withUnsafeBytes { Data($0) }.base64EncodedString() == "xknXtRcM6IrnHAUYev1ymEsUuB6mKuvw90gXDaU+ygI=")
        var sealer = FrameSealer(key: keys.initiatorToResponder)
        let ping = Frame(type: .ping, payload: Data([1, 2, 3]))
        let first = try sealer.seal(ping), second = try sealer.seal(ping)
        #expect(first.type == .sealed)
        #expect(first.payload.base64EncodedString() == "+7EGVNN7q0Lhnn62lox4WVSFPNZrhK4n5Q==")
        #expect(second.payload.base64EncodedString() == "IO9nZ1c0gHzz/aNgzamJe43ScUN6I389lw==")
        var opener = FrameOpener(key: keys.initiatorToResponder)
        let one = try opener.open(first), two = try opener.open(second)
        #expect(one == ping && two == ping)
    }

    @Test func sealedFramesRefuseReplayReorderTamperAndTheOtherDirectionsKey() throws {
        let keys = PeerHandshake.sessionKeys(secret: secret, initiator: "A", responder: "B", initiatorNonce: ni, responderNonce: nr)
        var sealer = FrameSealer(key: keys.initiatorToResponder)
        let a = try sealer.seal(Frame(type: .ping, payload: Data([1]))), b = try sealer.seal(Frame(type: .ping, payload: Data([2])))
        func fails(_ key: SymmetricKey, _ frames: [Frame]) -> Bool {
            var opener = FrameOpener(key: key)
            for f in frames { if (try? opener.open(f)) == nil { return true } }
            return false
        }
        var tampered = a
        tampered.payload[tampered.payload.startIndex] ^= 1
        #expect(fails(keys.initiatorToResponder, [b]))
        #expect(fails(keys.responderToInitiator, [a]))
        #expect(fails(keys.initiatorToResponder, [tampered]))
        #expect(fails(keys.initiatorToResponder, [a, a]))
        #expect(!fails(keys.initiatorToResponder, [a, b]))
    }

    @Test func aWholeFileChunkSealsAndOpens() throws {
        let key = SymmetricKey(size: .bits256)
        var sealer = FrameSealer(key: key), opener = FrameOpener(key: key)
        let chunk = FileChunk.frame(transferId: 7, data: Data((0..<MirrorProtocol.fileChunkSize).map { UInt8($0 & 0xFF) }))
        let sealed = try sealer.seal(chunk)
        #expect(sealed.payload.count == chunk.encoded().count + 16)
        let opened = try opener.open(sealed)
        #expect(opened == chunk)
    }

    // MARK: Rate limit

    @Test func rateLimitCapsAttemptsPerMinute() {
        var limiter = PeerRateLimiter()
        let t = Date(timeIntervalSince1970: 1000)
        for _ in 0..<10 { do { let ok = limiter.allow(host: "h", active: 0, now: t); #expect(ok) } }
        do { let ok = limiter.allow(host: "h", active: 0, now: t); #expect(!ok) }
        do { let ok = limiter.allow(host: "other", active: 0, now: t); #expect(ok) }
        do { let ok = limiter.allow(host: "h", active: 0, now: t.addingTimeInterval(61)); #expect(ok) }
    }

    @Test func rateLimitBlocksAHostThatKeepsFailingAndCapsActiveLinks() {
        var limiter = PeerRateLimiter()
        let t = Date(timeIntervalSince1970: 1000)
        for _ in 0..<3 { limiter.failed(host: "h", now: t) }
        do { let ok = limiter.allow(host: "h", active: 0, now: t.addingTimeInterval(10)); #expect(!ok) }
        do { let ok = limiter.allow(host: "h", active: 0, now: t.addingTimeInterval(301)); #expect(ok) }
        do { let ok = limiter.allow(host: "x", active: 4, now: t); #expect(!ok) }
    }

    // MARK: Relay

    @Test func relayMapsIdsBothWaysAndEndsOnAck() {
        var table = FileRelayTable()
        let tid = table.open(sender: "s", transferId: 1, target: "t", name: "a.png")
        #expect(tid >= 0x8000_0000)
        #expect(table.route(sender: "s", transferId: 1)?.targetTransferId == tid)
        #expect(table.route(sender: "s", transferId: 2) == nil)
        let route = table.route(target: "t", transferId: tid)
        #expect(route?.senderTransferId == 1 && route?.sender == "s")
        table.close(route!)
        #expect(table.count == 0 && table.route(target: "t", transferId: tid) == nil)
    }

    @Test func relayIdsNeverRepeatWhileOpen() {
        var table = FileRelayTable()
        let a = table.open(sender: "s1", transferId: 1, target: "t", name: "a")
        let b = table.open(sender: "s2", transferId: 1, target: "t", name: "b")
        #expect(a != b)
        #expect(table.route(target: "t", transferId: a)?.sender == "s1")
        #expect(table.route(target: "t", transferId: b)?.sender == "s2")
    }

    @Test func aTargetGoingAwayEndsItsRelaysForTheirSenders() {
        var table = FileRelayTable()
        _ = table.open(sender: "s", transferId: 1, target: "t", name: "a")
        _ = table.open(sender: "s", transferId: 2, target: "other", name: "b")
        let dropped = table.drop(connection: "t")
        #expect(dropped.receiving.map(\.senderTransferId) == [1])
        #expect(dropped.sent.isEmpty)
        #expect(table.count == 1)
    }

    @Test func aSenderGoingAwayCancelsOnTheTarget() {
        var table = FileRelayTable()
        let tid = table.open(sender: "s", transferId: 1, target: "t", name: "a")
        let dropped = table.drop(connection: "s")
        #expect(dropped.sent.map(\.targetTransferId) == [tid])
        #expect(table.count == 0)
    }

    // MARK: Picker

    private let creds = [
        PeerCredential(id: "P", name: "realme", family: .android, secret: ""),
        PeerCredential(id: "I", name: "iPad", family: .ipad, secret: ""),
    ]

    @Test func onlyTheMacMeansNoExtraStep() {
        let targets = SendTargets.list(macName: "Studio", macConnected: true, macPeers: [], credentials: creds, reachable: ["P"])
        #expect(targets.map(\.id) == ["mac"])
        #expect(!SendTargets.needsChoice(targets))
        #expect(SendTargets.defaultTarget(targets)?.route == .mac)
    }

    @Test func connectedPeersAreOfferedThroughTheMacWithTheMacFirst() {
        let targets = SendTargets.list(macName: "Studio", macConnected: true, macPeers: [PeerInfo(id: "P", name: "realme", family: .android)],
                                       credentials: creds, reachable: [])
        #expect(targets.map(\.route) == [.mac, .relay("P")])
        #expect(SendTargets.needsChoice(targets))
        #expect(SendTargets.defaultTarget(targets)?.id == "mac")
    }

    @Test func withoutTheMacReachablePeersAreDirectAndOthersSayWhatToDo() {
        let targets = SendTargets.list(macName: "Studio", macConnected: false, macPeers: [], credentials: creds, reachable: ["P"])
        #expect(targets.map(\.title) == ["Studio", "realme (direct)", "iPad"])
        #expect(targets[0].route == .unavailable)
        #expect(targets[1].route == .direct("P"))
        #expect(targets[2].note == "Open Mirror Howl on iPad to receive")
        #expect(SendTargets.needsChoice(targets))
        #expect(SendTargets.defaultTarget(targets)?.id == "P")
    }

    @Test func nothingReachableMeansNoPicker() {
        let targets = SendTargets.list(macName: "Studio", macConnected: false, macPeers: [], credentials: creds, reachable: [])
        #expect(!SendTargets.needsChoice(targets))
        #expect(SendTargets.defaultTarget(targets) == nil)
    }

    // MARK: One Send to sheet

    private let realme = PeerInfo(id: "P", name: "realme", family: .android)
    private let iPad = PeerInfo(id: "I", name: "iPad", family: .ipad)

    private func viaMac(_ peers: [PeerInfo]) -> [SendTarget] {
        SendTargets.list(macName: "Studio", macConnected: true, macPeers: peers, credentials: creds, reachable: [])
    }

    @Test func everySheetStartsOnTheMacNotTheLastChoice() {
        var first = SendChoice(targets: viaMac([realme]))
        do { let r = first.pick("P"); #expect(r) }
        do { let r = first.confirm(shownId: "P"); #expect(r?.route == .relay("P")) }
        // A new share: a new sheet, the Mac again.
        let second = SendChoice(targets: viaMac([realme]))
        #expect(second.selectedId == "mac")
        #expect(second.selected?.route == .mac)
        #expect(!second.picked)
    }

    @Test func nothingIsSentWithoutConfirm() {
        var choice = SendChoice(targets: viaMac([realme]))
        choice.update(viaMac([realme, iPad]))
        choice.update(viaMac([iPad]))
        choice.update(viaMac([realme]))
        #expect(!choice.confirmed)
        #expect(choice.selectedId == "mac")
    }

    @Test func sendGoesToTheRowShownCheckedOnly() {
        var choice = SendChoice(targets: viaMac([realme]))
        do { let r = choice.confirm(shownId: "mac"); #expect(r?.route == .mac) }
        var picked = SendChoice(targets: viaMac([realme]))
        picked.pick("P")
        // Send drawn with the Mac checked, but the selection moved before the tap: nothing is sent.
        do { let r = picked.confirm(shownId: "mac"); #expect(r == nil) }
        #expect(!picked.confirmed)
        do { let r = picked.confirm(shownId: "P"); #expect(r?.id == "P") }
    }

    @Test func sendIsTakenOnce() {
        var choice = SendChoice(targets: viaMac([realme]))
        do { let r = choice.confirm(shownId: "mac"); #expect(r != nil) }
        do { let r = choice.confirm(shownId: "mac"); #expect(r == nil) }
        do { let r = choice.pick("P"); #expect(!r) }
        #expect(choice.selectedId == "mac")
    }

    @Test func listUpdatesNeverMoveAPickedRow() {
        var choice = SendChoice(targets: viaMac([realme]))
        choice.pick("P")
        choice.update(viaMac([iPad, realme]))
        #expect(choice.selectedId == "P")
        // The picked device left: back to the Mac, and it is not picked again when it comes back.
        choice.update(viaMac([iPad]))
        #expect(choice.selectedId == "mac")
        #expect(!choice.picked)
        choice.update(viaMac([iPad, realme]))
        #expect(choice.selectedId == "mac")
    }

    @Test func unreachableRowsCannotBePicked() {
        var choice = SendChoice(targets: SendTargets.list(macName: "Studio", macConnected: false, macPeers: [], credentials: creds, reachable: ["P"]))
        #expect(choice.selectedId == "P") // the Mac is not connected: the device found directly
        do { let r = choice.pick("mac"); #expect(!r) }
        do { let r = choice.pick("I"); #expect(!r) }
        do { let r = choice.pick("nobody"); #expect(!r) }
        #expect(choice.selectedId == "P")
    }

    @Test func theMacTakesOverTheDefaultWhenItConnectsUnlessSomethingWasPicked() {
        let direct = SendTargets.list(macName: "Studio", macConnected: false, macPeers: [], credentials: creds, reachable: ["P"])
        var auto = SendChoice(targets: direct)
        auto.update(viaMac([realme]))
        #expect(auto.selectedId == "mac")
        var picked = SendChoice(targets: direct)
        picked.pick("P")
        picked.update(SendTargets.list(macName: "Studio", macConnected: false, macPeers: [], credentials: creds, reachable: ["P", "I"]))
        #expect(picked.selectedId == "P")
    }

    // MARK: Wire

    @Test func newMessagesAndFieldsRoundTrip() throws {
        let begin = FileBegin(transferId: 3, name: "a.png", size: 9, to: "P", from: "I", fromName: "iPad")
        #expect(try Frame.json(.fileBegin, begin).decodeJSON(FileBegin.self) == begin)
        let old = try JSONDecoder().decode(FileBegin.self, from: Data(#"{"transferId":1,"name":"x","size":2}"#.utf8))
        #expect(old.to == nil && old.from == nil)
        let hello = Hello(deviceId: "d", deviceName: "n", token: "t", role: .app, features: [MirrorProtocol.featurePeers])
        #expect(try Frame.json(.hello, hello).decodeJSON(Hello.self) == hello)
        let list = PeerList(peers: [PeerInfo(id: "P", name: "realme", family: .android)])
        let encoded = Frame.json(.peerList, list).encoded()
        var parser = FrameParser()
        let frames = try parser.append(encoded)
        #expect(frames.first?.type == .peerList)
        #expect(try frames.first?.decodeJSON(PeerList.self) == list)
        #expect(MirrorProtocol.features.contains(MirrorProtocol.featureFileRelay))
    }
}
