import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Input goes only to its own device")
struct InputRoutingTests {
    typealias C = CoreDeviceMatch.Candidate
    static let ipad = C(udid: "00008132-000A48343479001C", model: "iPad16,3", name: "Samik’s iPad")
    static let iphone = C(udid: "00008140-001170C43C93801C", model: "iPhone17,3", name: "iPhone")

    @Test func eachDeviceGetsItsOwnUDID() {
        let all = [Self.iphone, Self.ipad]
        #expect(CoreDeviceMatch.udid(model: "iPad16,3", name: "iPad", in: all) == Self.ipad.udid)
        #expect(CoreDeviceMatch.udid(model: "iPhone17,3", name: "iPhone", in: all) == Self.iphone.udid)
        #expect(CoreDeviceMatch.udid(model: "iPad16,3", name: "iPad", in: all.reversed()) == Self.ipad.udid)
    }

    @Test func noModelMeansNoDevice() {
        #expect(CoreDeviceMatch.match(model: "iPad13,1", name: "iPad", in: [Self.iphone, Self.ipad]) == .missing)
        #expect(CoreDeviceMatch.match(model: "", name: "iPhone", in: [Self.iphone]) == .missing)
        #expect(CoreDeviceMatch.match(model: "", name: "", in: [C(udid: "x", model: "", name: "")]) == .missing)
    }

    @Test func twoOfAModelNeedAnExactName() {
        let other = C(udid: "00008140-AAAA", model: "iPhone17,3", name: "Work iPhone")
        let all = [Self.iphone, other, Self.ipad]
        #expect(CoreDeviceMatch.udid(model: "iPhone17,3", name: "Work iPhone", in: all) == other.udid)
        #expect(CoreDeviceMatch.udid(model: "iPhone17,3", name: "iPhone", in: all) == Self.iphone.udid)
        // Never the first one by chance.
        #expect(CoreDeviceMatch.match(model: "iPhone17,3", name: "Phone", in: all) == .ambiguous(count: 2))
        #expect(CoreDeviceMatch.match(model: "iPhone17,3", name: "", in: all) == .ambiguous(count: 2))
        let twins = [Self.iphone, C(udid: "00008140-BBBB", model: "iPhone17,3", name: "iPhone")]
        #expect(CoreDeviceMatch.match(model: "iPhone17,3", name: "iPhone", in: twins) == .ambiguous(count: 2))
    }

    @Test func peerUDIDComesFromTheHandshake() {
        let peer: XPCValue = .dictionary([("Properties", .dictionary([("UniqueDeviceID", .string(Self.ipad.udid))]))])
        #expect(CoreDeviceProtocol.peerUDID(peerInfo: peer) == Self.ipad.udid)
        #expect(CoreDeviceProtocol.peerUDID(peerInfo: .dictionary([])) == nil)
    }

    // MARK: The blind Start tap

    let start = Date(timeIntervalSince1970: 1000)

    @Test func freshReportWithTheAppInFrontMayTap() {
        #expect(QuickSheetGuard.mayTap(reportedAt: start.addingTimeInterval(0.3), attemptStart: start, now: start.addingTimeInterval(0.35), appInFront: true))
        // iPad: tapped 0.5 s after the report.
        #expect(QuickSheetGuard.mayTap(reportedAt: start.addingTimeInterval(0.3), attemptStart: start, now: start.addingTimeInterval(0.8), appInFront: true))
        // Reported with the app's "opened the sheet" message just before the start.
        #expect(QuickSheetGuard.mayTap(reportedAt: start.addingTimeInterval(-0.5), attemptStart: start, now: start.addingTimeInterval(0.1), appInFront: true))
    }

    @Test func noReportNeverTaps() {
        #expect(!QuickSheetGuard.mayTap(reportedAt: nil, attemptStart: start, now: start.addingTimeInterval(1), appInFront: true))
    }

    @Test func appNotInFrontNeverTaps() {
        #expect(!QuickSheetGuard.mayTap(reportedAt: start.addingTimeInterval(0.2), attemptStart: start, now: start.addingTimeInterval(0.3), appInFront: false))
    }

    @Test func staleReportNeverTaps() {
        // A report from an earlier start.
        #expect(!QuickSheetGuard.mayTap(reportedAt: start.addingTimeInterval(-5), attemptStart: start, now: start.addingTimeInterval(0.1), appInFront: true))
        // Seen on iPhone: the tap went out 2.7 s after the report (the tunnel was reconnecting); the sheet may be gone.
        #expect(!QuickSheetGuard.mayTap(reportedAt: start.addingTimeInterval(0.2), attemptStart: start, now: start.addingTimeInterval(2.9), appInFront: true))
        #expect(!QuickSheetGuard.mayTap(reportedAt: start.addingTimeInterval(0.2), attemptStart: start, now: start.addingTimeInterval(1.25), appInFront: true))
    }
}
