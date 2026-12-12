import Foundation
import Testing
@testable import MirrorHowlKit

/// A sheet whose picture arrives `countdown` after the tap that took, and whose screen reads are slow (a CoreDevice
/// screenshot and text recognition take about a second on a real device).
actor SlowSheet {
    let countdown: Duration
    let readTime: Duration
    var tookAt: ContinuousClock.Instant?
    var reads = 0
    var readsAfterStart = 0
    init(countdown: Duration, readTime: Duration) { self.countdown = countdown; self.readTime = readTime }

    func tapped() { if tookAt == nil { tookAt = ContinuousClock.now } }
    var streamingSince: ContinuousClock.Instant? { tookAt.map { $0 + countdown } }
    func streaming() -> Bool { streamingSince.map { ContinuousClock.now >= $0 } ?? false }

    func screen() async -> [ScreenTextItem] {
        reads += 1
        if tookAt != nil { readsAfterStart += 1 }
        let shown = [ScreenTextItem(text: "Screen Sharing", x: 140, y: 390, width: 110, height: 20),
                     ScreenTextItem(text: tookAt == nil ? "Start Sharing" : "Stop Sharing", x: 150, y: 488, width: 90, height: 16)]
        try? await Task.sleep(for: readTime)
        return shown
    }
}

actor SlowSheetTapper: TouchInjector {
    let sheet: SlowSheet
    init(_ sheet: SlowSheet) { self.sheet = sheet }
    nonisolated var injectorName: String { "fast touch (CoreDevice)" }
    func isReady() async -> Bool { true }
    func tap(nx: Double, ny: Double, hold: Double) async throws { await sheet.tapped() }
    func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws {}
    func button(_ name: HIDButton, hold: Double) async throws {}
    func keys(_ strokes: [KeyStroke]) async throws {}
}

@Suite("Screen sharing returns when the picture arrives")
struct ScreenShareTimingTests {
    func automation(_ sheet: SlowSheet, quick: Bool) -> ScreenShareAutomation {
        let control = DeviceControl(touch: SlowSheetTapper(sheet), services: FakeServices(),
                                    geometry: { (CGSizeValue(width: 393, height: 852), .portrait) })
        var a = ScreenShareAutomation(control: control, openPicker: {}, readScreen: { await sheet.screen() },
                                      isStreaming: { await sheet.streaming() }, appInFront: { true })
        a.knownUnlocked = true
        a.quickTapSettle = .zero
        a.quickRetryInterval = .milliseconds(5)
        a.quickWait = .milliseconds(100) // shorter than the countdown, as on a device where the broadcast connects late
        a.settle = .milliseconds(300)
        a.finishInBackground = true
        if quick { a.quickStart = { await sheet.tapped(); return (196, 496) } }
        return a
    }

    /// The bug: once the tap took, the flow kept reading the screen (a second per read on a device) and only noticed
    /// the picture after the read in flight, then closed the panel before answering. Now it waits for the picture
    /// alone and answers at once.
    @Test func theFastPathAnswersRightAfterThePicture() async throws {
        let sheet = SlowSheet(countdown: .milliseconds(900), readTime: .milliseconds(800))
        let message = try await automation(sheet, quick: true).start()
        let answeredAt = ContinuousClock.now
        #expect(message.hasPrefix("Screen sharing started."))
        let since = try #require(await sheet.streamingSince)
        // Before: a read in flight and the panel closing (more reads) came first. A loose bound: the suite runs beside
        // CPU-heavy tests; the read count is the strict check.
        #expect(answeredAt - since < .milliseconds(1500))
        #expect(await sheet.readsAfterStart <= 1) // the one read that saw Stop Sharing
    }

    @Test func theSlowPathStopsReadingOnceTheSheetShowsStop() async throws {
        let sheet = SlowSheet(countdown: .milliseconds(1200), readTime: .milliseconds(800))
        let message = try await automation(sheet, quick: false).start()
        let answeredAt = ContinuousClock.now
        #expect(message.hasPrefix("Screen sharing started."))
        let since = try #require(await sheet.streamingSince)
        // Before: a read in flight and the panel closing (more reads) came first. A loose bound: the suite runs beside
        // CPU-heavy tests; the read count is the strict check.
        #expect(answeredAt - since < .milliseconds(1500))
        #expect(await sheet.readsAfterStart <= 1)
    }

    /// Seen on the iPad: the picture arrived while a screen read (seconds long there) was still in flight, and the
    /// answer waited for that read. A read in flight is now dropped as soon as the picture arrives.
    @Test func aReadInFlightDoesNotHoldTheAnswer() async throws {
        let sheet = SlowSheet(countdown: .milliseconds(300), readTime: .seconds(3))
        let message = try await automation(sheet, quick: true).start()
        let answeredAt = ContinuousClock.now
        #expect(message.hasPrefix("Screen sharing started."))
        let since = try #require(await sheet.streamingSince)
        #expect(answeredAt - since < .milliseconds(1500)) // before: the rest of the 3 s read
    }

    @Test func aReadFinishesWhenNothingArrives() async throws {
        let sheet = SlowSheet(countdown: .seconds(60), readTime: .milliseconds(100))
        let read = await automation(sheet, quick: false).readUnlessStreaming()
        let items = try #require(try read?.get())
        #expect(items.map(\.text) == ["Screen Sharing", "Start Sharing"])
    }
}
