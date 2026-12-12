import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Links and text shared like AirDrop")
struct ShareItemsTests {
    @Test func aLoneWebURLIsALinkAnythingElseIsText() {
        #expect(ShareItems.make(itemId: 1, text: " https://example.com/a?b=1 \n").kind == .link)
        #expect(ShareItems.make(itemId: 1, text: "https://example.com/a").text == "https://example.com/a")
        #expect(ShareItems.make(itemId: 1, text: "see https://example.com").kind == .text)
        #expect(ShareItems.make(itemId: 1, text: "ftp://example.com/file").kind == .text)
        #expect(ShareItems.make(itemId: 1, text: "hello").kind == .text)
    }

    @Test func onlyHTTPAndHTTPSOpenByThemselves() {
        #expect(ShareItems.webURL("https://example.com") != nil)
        #expect(ShareItems.webURL("HTTP://example.com/x") != nil)
        #expect(ShareItems.webURL("javascript:alert(1)") == nil)
        #expect(ShareItems.webURL("file:///etc/passwd") == nil)
        #expect(ShareItems.webURL("mirrorhowl://pair?code=1") == nil)
        #expect(ShareItems.webURL("tel:123") == nil)
        #expect(ShareItems.webURL("https://") == nil)
    }

    @Test func textIsCappedAndEmptyIsRefused() {
        #expect(ShareItems.problem(ShareItem(itemId: 1, kind: .text, text: String(repeating: "a", count: ShareItems.maxTextBytes))) == nil)
        #expect(ShareItems.problem(ShareItem(itemId: 1, kind: .text, text: String(repeating: "a", count: ShareItems.maxTextBytes + 1))) != nil)
        #expect(ShareItems.problem(ShareItem(itemId: 1, kind: .text, text: "  \n")) != nil)
    }

    @Test func headlines() {
        #expect(ShareItems.headline(.link, text: "https://www.apple.com/mac", title: nil) == "www.apple.com")
        #expect(ShareItems.headline(.link, text: "https://x.com", title: "Page") == "Page")
        #expect(ShareItems.headline(.text, text: "first line\nsecond", title: nil) == "first line")
    }

    @Test func receivedListKeepsTheNewestFirstUpToTheLimit() {
        var list = ReceivedShareItems()
        for i in 0..<(ReceivedShareItems.limit + 5) { list.add(ReceivedShareItem(kind: .text, text: "\(i)", from: "iPad")) }
        #expect(list.items.count == ReceivedShareItems.limit)
        #expect(list.items.first?.text == "\(ReceivedShareItems.limit + 4)")
        #expect(ReceivedShareItems.decode(list.encoded()) == list)
        let id = list.items[0].id
        list.remove(id: id)
        #expect(!list.items.contains { $0.id == id })
    }

    @Test func itemFrameRoundTrips() throws {
        let item = ShareItem(itemId: 4, kind: .link, text: "https://example.com", title: "Example", to: "P")
        #expect(try Frame.json(.shareItem, item, channel: .file).decodeJSON(ShareItem.self) == item)
        #expect(MessageType.shareItem.rawValue == 0x5B)
        #expect(MirrorProtocol.features.contains(MirrorProtocol.featureItems))
    }
}
