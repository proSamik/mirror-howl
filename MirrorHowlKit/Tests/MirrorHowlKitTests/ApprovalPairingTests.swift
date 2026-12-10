import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Pairing by approval")
struct ApprovalPairingTests {
    let deviceNonce = Data(repeating: 1, count: 16).base64EncodedString()
    let macNonce = Data(repeating: 2, count: 16).base64EncodedString()

    @Test func bothSidesShowTheSameNumber() throws {
        let a = try #require(ApprovalPairing.comparisonNumber(deviceNonce: deviceNonce, macNonce: macNonce))
        #expect(a.count == 6 && a.allSatisfy(\.isNumber))
        #expect(ApprovalPairing.comparisonNumber(deviceNonce: deviceNonce, macNonce: macNonce) == a)
        // The order matters (device first), and a bad nonce gives nothing.
        #expect(ApprovalPairing.comparisonNumber(deviceNonce: macNonce, macNonce: deviceNonce) != a)
        #expect(ApprovalPairing.comparisonNumber(deviceNonce: "short", macNonce: macNonce) == nil)
        // Fixed vector for other implementations (Android): SHA-256("mirrorhowl-pair-v1" + 16x01 + 16x02).
        #expect(a == "040554") // computed with Python hashlib
        #expect(ApprovalPairing.spaced("482913") == "482 913")
    }

    @Test func noncesAreRandom16Bytes() {
        let n = ApprovalPairing.makeNonce()
        #expect(Data(base64Encoded: n)?.count == 16)
        #expect(n != ApprovalPairing.makeNonce())
    }

    @Test func messagesRoundTrip() throws {
        let req = PairApprovalRequest(deviceId: "D", deviceName: "iPad", deviceFamily: "ipad", model: "iPad16,3", nonce: deviceNonce)
        #expect(MessageType.pairApprovalRequest.rawValue == 0x05 && MessageType.pairChallenge.rawValue == 0x06)
        #expect(MessageType.pairInvite.rawValue == 0x07 && MessageType.pairDecision.rawValue == 0x08)
        #expect(try Frame.json(.pairApprovalRequest, req).decodeJSON(PairApprovalRequest.self) == req)
        let invite = PairInvite(macName: "Mac", serviceName: "Mac", nonce: macNonce)
        #expect(try Frame.json(.pairInvite, invite).decodeJSON(PairInvite.self) == invite)
        #expect(String(decoding: Frame.json(.pairChallenge, PairChallenge(nonce: "x")).payload, as: UTF8.self) == #"{"nonce":"x"}"#)
        #expect(try Frame.json(.pairDecision, PairDecision(allow: false)).decodeJSON(PairDecision.self).allow == false)
    }

    @Test func advertAndAvailableDevices() throws {
        let txt = ApprovalPairing.advertTXT(deviceId: "D", name: "iPad", family: .ipad, model: "iPad16,3")
        let d = try #require(AvailableDevice(serviceName: "iPad", txt: txt))
        #expect(d.id == "D" && d.family == .ipad && d.model == "iPad16,3")
        #expect(AvailableDevice(serviceName: "x", txt: ["id": "D", "pv": "99"]) == nil)
        #expect(AvailableDevice(serviceName: "x", txt: ["pv": "1"]) == nil)
        #expect(AvailableDevice(serviceName: "p", txt: ["id": "A", "pv": "1", "family": "android"])?.family == .android)
    }

    @Test func gateAllowsFiveInFiveMinutes() {
        var gate = ApprovalGate()
        let t = Date()
        var admitted: [Bool] = []
        for _ in 0..<5 { admitted.append(gate.admit(now: t)) }
        admitted.append(gate.admit(now: t.addingTimeInterval(10)))
        admitted.append(gate.admit(now: t.addingTimeInterval(301)))
        #expect(admitted == [true, true, true, true, true, false, true])
    }

    @Test func approveIssuesAToken() {
        var book = PairingBook()
        let d = book.approve(deviceId: "D", name: "iPad")
        #expect(d.token.count == 64 && book.devices == [d])
        #expect(book.authenticate(Hello(deviceId: "D", deviceName: "iPad", token: d.token, role: .app)) == d)
    }

    @Test func androidFamily() throws {
        #expect(DeviceFamily.android.name == "Android" && !DeviceFamily.android.isApple)
        let info = #"{"deviceId":"A","name":"realme","model":"RMX","systemName":"Android","systemVersion":"14","screenWidthPoints":1,"screenHeightPoints":2,"screenWidthPixels":3,"screenHeightPixels":4,"scale":2,"orientation":1,"deviceFamily":"android"}"#
        #expect(try JSONDecoder().decode(DeviceInfo.self, from: Data(info.utf8)).family == .android)
    }
}
