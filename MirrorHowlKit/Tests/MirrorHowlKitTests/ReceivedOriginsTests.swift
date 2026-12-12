import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Received files: which device sent them")
struct ReceivedOriginsTests {
    private func file(_ name: String, _ seconds: TimeInterval, from: String = "", deviceId: String? = nil) -> ReceivedFileInfo {
        ReceivedFileInfo(name: name, path: "/r/\(name)", size: 1, receivedAt: Date(timeIntervalSince1970: seconds), from: from, deviceId: deviceId)
    }

    @Test func fillsInTheSenderOfKnownFiles() {
        var o = ReceivedOrigins()
        o.record(name: "a.png", deviceId: "phone", deviceName: "realme")
        let files = o.apply(to: [file("a.png", 1), file("old.txt", 0)])
        #expect(files[0].deviceId == "phone" && files[0].from == "realme")
        #expect(files[1].deviceId == nil && files[1].from == "")
    }

    @Test func keepsANameAlreadyGiven() {
        var o = ReceivedOrigins()
        o.record(name: "a.png", deviceId: "phone", deviceName: "Old name")
        #expect(o.apply(to: [file("a.png", 1, from: "realme")])[0].from == "realme")
    }

    @Test func panelListsOwnFilesThenEarlierNewestFirst() {
        let files = [file("1", 1, deviceId: "ipad"), file("2", 2, deviceId: "phone"), file("3", 3), file("4", 4, deviceId: "phone"), file("5", 5)]
        let panel = ReceivedOrigins.panel(files, deviceId: "phone")
        #expect(panel.own.map(\.name) == ["4", "2"])
        #expect(panel.earlier.map(\.name) == ["5", "3"])
        #expect(ReceivedOrigins.panel(files, deviceId: "ipad").own.map(\.name) == ["1"])
    }

    @Test func aReusedNameBelongsToTheLatestSender() {
        var o = ReceivedOrigins()
        o.record(name: "a.png", deviceId: "phone", deviceName: "realme")
        o.record(name: "a.png", deviceId: "ipad", deviceName: "iPad")
        #expect(o.byName["a.png"]?.deviceId == "ipad")
        #expect(o.byName.count == 1)
    }

    @Test func pruneForgetsDeletedFiles() {
        var o = ReceivedOrigins()
        o.record(name: "a", deviceId: "p", deviceName: "P")
        o.record(name: "b", deviceId: "p", deviceName: "P")
        o.prune(keeping: ["b"])
        #expect(Set(o.byName.keys) == ["b"])
        // The order list was pruned too: filling to the limit keeps "b" until it is the oldest.
        for i in 0..<(ReceivedOrigins.limit - 1) { o.record(name: "n\(i)", deviceId: "p", deviceName: "P") }
        #expect(o.byName["b"] != nil)
        o.record(name: "last", deviceId: "p", deviceName: "P")
        #expect(o.byName["b"] == nil && o.byName.count == ReceivedOrigins.limit)
    }

    @Test func survivesSavingAndBadData() {
        var o = ReceivedOrigins()
        o.record(name: "a b.png", deviceId: "phone", deviceName: "realme")
        #expect(ReceivedOrigins.decode(o.encoded()) == o)
        #expect(ReceivedOrigins.decode(Data("nope".utf8)) == ReceivedOrigins())
        #expect(ReceivedOrigins.decode(nil) == ReceivedOrigins())
    }

    @Test func oldListsWithoutDeviceIdStillDecode() throws {
        let json = #"{"name":"a.png","path":"/r/a.png","size":3,"receivedAt":0,"from":"iPad"}"#
        let f = try JSONDecoder().decode(ReceivedFileInfo.self, from: Data(json.utf8))
        #expect(f.deviceId == nil && f.from == "iPad")
    }
}
