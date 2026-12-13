import Foundation
import Testing
@testable import MirrorHowlKit

struct ReceivedListTests {
    private func file(_ name: String) -> ReceivedFileInfo {
        ReceivedFileInfo(name: name, path: "/r/\(name)", size: 1, receivedAt: Date(), from: "iPad")
    }

    @Test func removedFilesLeaveTheListButAComingBackFileShows() {
        let files = [file("a.png"), file("b.png"), file("c.png")]
        var hidden = HiddenReceivedFiles()
        hidden.hide(["/r/a.png", "/r/c.png"])
        #expect(hidden.visible(files).map(\.name) == ["b.png"])
        // The same name received again is listed again.
        hidden.unhide("/r/a.png")
        #expect(hidden.visible(files).map(\.name) == ["a.png", "b.png"])
        #expect(hidden.array == ["/r/c.png"])
    }

    @Test func hiddenPathsOfDeletedFilesAreForgotten() {
        var hidden = HiddenReceivedFiles(paths: ["/r/a.png", "/r/gone.png"])
        hidden.prune(keeping: ["/r/a.png", "/r/b.png"])
        #expect(hidden.paths == ["/r/a.png"])
        #expect(HiddenReceivedFiles(paths: hidden.array) == hidden)
    }

    @Test func clearAsksWithCounts() {
        #expect(ReceivedClearText.question(files: 3, links: 0, texts: 0) == "Remove 3 files from the list?")
        #expect(ReceivedClearText.question(files: 1, links: 0, texts: 0) == "Remove 1 file from the list?")
        #expect(ReceivedClearText.question(files: 2, links: 1, texts: 0) == "Remove 2 files and 1 link from the list?")
        #expect(ReceivedClearText.question(files: 2, links: 1, texts: 4) == "Remove 2 files, 1 link and 4 texts from the list?")
        #expect(ReceivedClearText.question(files: 0, links: 0, texts: 2) == "Remove 2 texts from the list?")
        #expect(ReceivedClearText.question(files: 0, recordings: 1, links: 0, texts: 0) == "Remove 1 recording from the list?")
        #expect(ReceivedClearText.question(files: 1, recordings: 2, links: 1, texts: 0) == "Remove 1 file, 2 recordings and 1 link from the list?")
        #expect(ReceivedClearText.message(files: 3) == "The files stay in Finder.")
        #expect(ReceivedClearText.message(files: 1) == "The file stays in Finder.")
        #expect(ReceivedClearText.message(files: 0) == nil)
        #expect(ReceivedClearText.trashQuestion(files: 2) == "Move 2 files to the Trash?")
        for text in [ReceivedClearText.question(files: 2, links: 1, texts: 4), ReceivedClearText.trashQuestion(files: 1)] {
            #expect(!text.contains(" · "))
        }
    }

    @Test func severalLinksAndTextsComeOffTogether() {
        var list = ReceivedShareItems()
        for i in 0..<4 { list.add(ReceivedShareItem(kind: .text, text: "\(i)", from: "iPad")) }
        let gone = Set(list.items.prefix(2).map(\.id))
        list.remove(ids: gone)
        #expect(list.items.map(\.text) == ["1", "0"])
        list.remove(ids: Set(list.items.map(\.id)))
        #expect(list.items.isEmpty)
    }

    @Test func screenshotsAreTrackedNotScanned() {
        var shots = TakenScreenshots()
        let a = ReceivedFileInfo(name: "iPhone Screenshot 1.png", path: "/Desktop/iPhone Screenshot 1.png", size: 9, receivedAt: Date(), from: "iPhone", deviceId: "D1")
        let b = ReceivedFileInfo(name: "iPhone Screenshot 2.png", path: "/Desktop/iPhone Screenshot 2.png", size: 9, receivedAt: Date(), from: "iPhone", deviceId: "D1")
        shots.add(a)
        shots.add(b)
        shots.add(a) // saved again at the same path: first, once
        #expect(shots.files.map(\.path) == [a.path, b.path])
        // Saved with the settings and read back.
        #expect(TakenScreenshots.decode(shots.encoded()) == shots)
        #expect(TakenScreenshots.decode(nil).files.isEmpty)
        // Moved or deleted in Finder: forgotten. Remove from List: forgotten, the file is not touched here.
        shots.prune { $0 == a.path }
        #expect(shots.files == [a])
        shots.remove([a.path])
        #expect(shots.files.isEmpty)
        #expect(ReceivedEntry.screenshot(a.path).path == a.path)
        #expect(ReceivedClearText.question(files: 1, screenshots: 2, links: 0, texts: 0) == "Remove 1 file and 2 screenshots from the list?")
    }

    @Test func entriesTellFilesAndItemsApart() {
        let id = UUID()
        let set: Set<ReceivedEntry> = [.file("/r/a.png"), .item(id), .file("/r/a.png"), .recording("/m/a.mov")]
        #expect(set.count == 3)
        #expect(ReceivedEntry.recording("/m/a.mov").path == "/m/a.mov" && ReceivedEntry.item(id).path == nil)
    }
}
