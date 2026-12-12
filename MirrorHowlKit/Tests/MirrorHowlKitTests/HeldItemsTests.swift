import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Waiting for a device: the Mac holds items for an away device")
struct HeldItemsTests {
    let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func file(_ id: UInt32, _ name: String = "photo.png") -> RelayHolds.Content {
        .file(FileBegin(transferId: id, name: name, size: 10, contentType: "public.png", to: "IPHONE"))
    }

    private func link(_ id: UInt32) -> RelayHolds.Content {
        .item(ShareItem(itemId: id, kind: .link, text: "https://example.com/a", title: "Example", to: "IPHONE"))
    }

    @Test func heldUntilTheRecipientConnectsThenReleasedOldestFirst() {
        var holds = RelayHolds()
        do { let r = holds.hold(link(1), for: "IPHONE", sender: "realme-conn", senderTransferId: 1, senderDeviceId: "REALME", senderName: "realme", now: t0); #expect(r != nil) }
        do { let r = holds.hold(file(2), for: "IPHONE", sender: "realme-conn", senderTransferId: 2, senderDeviceId: "REALME", senderName: "realme", now: t0); #expect(r != nil) }
        do { let r = holds.hold(file(3), for: "IPAD", sender: "realme-conn", senderTransferId: 3, senderDeviceId: "REALME", senderName: "realme", now: t0); #expect(r != nil) }
        #expect(holds.count(for: "IPHONE") == 2)
        let released = holds.release("IPHONE")
        #expect(released.map(\.senderTransferId) == [1, 2])
        #expect(released.map(\.kind) == [.link, .photo])
        #expect(released.map(\.title) == ["Example", "photo.png"])
        #expect(holds.count(for: "IPHONE") == 0)
        #expect(holds.count(for: "IPAD") == 1)
        #expect(holds.release("IPHONE").isEmpty)
    }

    @Test func theSameTransferIsHeldOnce() {
        var holds = RelayHolds()
        do { let r = holds.hold(file(7), for: "IPHONE", sender: "c", senderTransferId: 7, senderDeviceId: nil, senderName: "realme"); #expect(r != nil) }
        do { let r = holds.hold(file(7), for: "IPHONE", sender: "c", senderTransferId: 7, senderDeviceId: nil, senderName: "realme"); #expect(r == nil) }
        do { let r = holds.hold(file(7), for: "IPHONE", sender: "other", senderTransferId: 7, senderDeviceId: nil, senderName: "iPad"); #expect(r != nil) }
    }

    @Test func expiresAfterTenMinutesAndNeverLater() {
        var holds = RelayHolds()
        _ = holds.hold(file(1), for: "IPHONE", sender: "c", senderTransferId: 1, senderDeviceId: nil, senderName: "realme", now: t0)
        _ = holds.hold(link(2), for: "IPHONE", sender: "c", senderTransferId: 2, senderDeviceId: nil, senderName: "realme", now: t0 + 300)
        #expect(holds.expire(now: t0 + 599).isEmpty)
        do { let r = holds.expire(now: t0 + 600); #expect(r.map(\.senderTransferId) == [1]) }
        do { let r = holds.expire(now: t0 + 900); #expect(r.map(\.senderTransferId) == [2]) }
        #expect(holds.entries.isEmpty)
        #expect(HoldNotices.holdLimit == 600)
    }

    @Test func aSenderThatLeavesTakesItsFilesButNotItsLinks() {
        var holds = RelayHolds()
        _ = holds.hold(file(1), for: "IPHONE", sender: "c", senderTransferId: 1, senderDeviceId: nil, senderName: "realme")
        _ = holds.hold(link(2), for: "IPHONE", sender: "c", senderTransferId: 2, senderDeviceId: nil, senderName: "realme")
        do { let r = holds.dropSender("c"); #expect(r.map(\.senderTransferId) == [1]) }
        do { let r = holds.release("IPHONE"); #expect(r.map(\.senderTransferId) == [2]) }
    }

    @Test func bytesThatArriveBeforeTheWaitAreKeptInOrderWithTheirEnd() {
        var holds = RelayHolds()
        _ = holds.hold(file(1), for: "IPHONE", sender: "c", senderTransferId: 1, senderDeviceId: nil, senderName: "realme")
        do { let r = holds.chunk(sender: "c", transferId: 1, data: Data([1, 2])); #expect(r == .held) }
        do { let r = holds.chunk(sender: "c", transferId: 1, data: Data([3])); #expect(r == .held) }
        do { let r = holds.chunk(sender: "c", transferId: 9, data: Data([3])); #expect(r == .notHeld) }
        do { let r = holds.end(sender: "c", transferId: 1); #expect(r) }
        do { let r = holds.end(sender: "c", transferId: 9); #expect(!r) }
        let e = holds.release("IPHONE")[0]
        #expect(e.chunks == [Data([1, 2]), Data([3])])
        #expect(e.ended)
        #expect(e.bufferedBytes == 3)
    }

    @Test func linksTakeNoChunks() {
        var holds = RelayHolds()
        _ = holds.hold(link(1), for: "IPHONE", sender: "c", senderTransferId: 1, senderDeviceId: nil, senderName: "realme")
        do { let r = holds.chunk(sender: "c", transferId: 1, data: Data([1])); #expect(r == .notHeld) }
    }

    @Test func memoryStaysBounded() {
        var holds = RelayHolds()
        holds.maxBufferedPerFile = 10
        holds.maxBufferedTotal = 15
        holds.maxEntries = 2
        _ = holds.hold(file(1), for: "IPHONE", sender: "c", senderTransferId: 1, senderDeviceId: nil, senderName: "realme")
        _ = holds.hold(file(2), for: "IPAD", sender: "c", senderTransferId: 2, senderDeviceId: nil, senderName: "realme")
        do { let r = holds.hold(link(3), for: "IPHONE", sender: "c", senderTransferId: 3, senderDeviceId: nil, senderName: "realme"); #expect(r == nil) }
        do { let r = holds.chunk(sender: "c", transferId: 1, data: Data(count: 10)); #expect(r == .held) }
        do { let r = holds.chunk(sender: "c", transferId: 1, data: Data(count: 1)); #expect(r == .overLimit) } // over the file's cap
        do { let r = holds.chunk(sender: "c", transferId: 2, data: Data(count: 5)); #expect(r == .overLimit) } // over the total cap
        do { let r = holds.cancel(sender: "c", transferId: 1); #expect(r != nil) }
        #expect(holds.bufferedBytes == 5)
        do { let r = holds.hold(link(3), for: "IPHONE", sender: "c", senderTransferId: 3, senderDeviceId: nil, senderName: "realme"); #expect(r != nil) }
    }

    @Test func messagesRoundTripAndUnknownKindsReadAsFiles() throws {
        let wait = FileWait(transferId: 7, waiting: true, message: HoldNotices.waiting("iPhone"))
        let frame = Frame.json(.fileWait, wait, channel: .file)
        #expect(frame.type.rawValue == 0x5C)
        #expect(try frame.decodeJSON(FileWait.self) == wait)
        let notice = ItemWaiting(fromName: "realme", kind: .photo, name: "photo.png")
        let n = Frame.json(.itemWaiting, notice)
        #expect(n.type.rawValue == 0x5D)
        #expect(try n.decodeJSON(ItemWaiting.self) == notice)
        let json = String(decoding: n.payload, as: UTF8.self)
        #expect(json.contains("\"kind\":\"photo\""))
        let future = try JSONDecoder().decode(ItemWaiting.self, from: Data(#"{"fromName":"realme","kind":"sticker"}"#.utf8))
        #expect(future.kind == .file)
        // An older Mac's peer list (no `away`) still decodes; `away` is only written when set.
        let old = try JSONDecoder().decode(PeerList.self, from: Data(#"{"peers":[{"id":"A","name":"iPad","family":"ipad"}]}"#.utf8))
        #expect(old.peers[0].away == nil)
        let away = String(decoding: try JSONEncoder().encode(PeerInfo(id: "A", name: "iPhone", family: .iphone, away: true)), as: UTF8.self)
        #expect(away.contains("\"away\":true"))
        #expect(MirrorProtocol.features.contains(MirrorProtocol.featureHold))
    }

    @Test func wordsAreTheSameEverywhere() {
        #expect(HoldNotices.sentYou("realme", .photo) == "realme sent you a photo")
        #expect(HoldNotices.sentYou("realme", .text) == "realme sent you text")
        #expect(HoldNotices.openToReceive("iPhone") == "Open Mirror Howl on iPhone to receive")
        #expect(HoldNotices.waiting("iPhone") == "Waiting for iPhone: open Mirror Howl on iPhone to receive.")
        #expect(HoldNotices.notOpen("iPhone") == "iPhone isn't open. Ask them to open Mirror Howl, then send again.")
        #expect(ItemNoticeKind.of(fileName: "IMG_1.HEIC") == .photo)
        #expect(ItemNoticeKind.of(fileName: "notes.pdf") == .file)
        #expect(ItemNoticeKind.of(fileName: "x", contentType: "image/png") == .photo)
        #expect(ItemNoticeKind.of(.link) == .link)
    }

    @Test func awayDevicesAreListedLastAndStillReachableThroughTheMac() {
        let peers = [PeerInfo(id: "B", name: "iPhone", family: .iphone, away: true), PeerInfo(id: "A", name: "realme", family: .android)]
        let targets = SendTargets.list(macName: "Mac", macConnected: true, macPeers: peers, credentials: [], reachable: [])
        #expect(targets.map(\.id) == ["mac", "A", "B"])
        #expect(targets[2].route == .relay("B"))
        #expect(targets[2].isAvailable)
        #expect(targets[2].note == "Open Mirror Howl on iPhone to receive")
        #expect(targets[1].note == nil)
        #expect(SendTargets.needsChoice(targets))
    }
}
