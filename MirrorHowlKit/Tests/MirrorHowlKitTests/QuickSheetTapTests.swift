import Foundation
import Testing
@testable import MirrorHowlKit

/// The iPhone's sharing sheet as measured on iOS 27: Start turns into Stop Sharing at once, a second tap there cancels,
/// and the picture only arrives after a countdown of about 3 s. `ignoredTaps` taps land before it takes touches.
actor CountdownSheet {
    var ignoredTaps: Int
    var sharing = false
    var taps = 0
    init(ignoredTaps: Int) { self.ignoredTaps = ignoredTaps }

    func tapped() {
        taps += 1
        if ignoredTaps > 0 { ignoredTaps -= 1; return }
        sharing.toggle()
    }

    func screen() -> [ScreenTextItem] {
        [ScreenTextItem(text: "Screen Sharing", x: 140, y: 390, width: 110, height: 20),
         ScreenTextItem(text: sharing ? "Stop Sharing" : "Start Sharing", x: 150, y: 488, width: 90, height: 16)]
    }
}

actor SheetTapper: TouchInjector {
    let sheet: CountdownSheet
    init(_ sheet: CountdownSheet) { self.sheet = sheet }
    nonisolated var injectorName: String { "fast touch (CoreDevice)" }
    func isReady() async -> Bool { true }
    func tap(nx: Double, ny: Double, hold: Double) async throws { await sheet.tapped() }
    func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws {}
    func button(_ name: HIDButton, hold: Double) async throws {}
    func keys(_ strokes: [KeyStroke]) async throws {}
}

@Suite("Quick tap on the sharing sheet")
struct QuickSheetTapTests {
    static let phone = CGSizeValue(width: 393, height: 852)

    func automation(_ sheet: CountdownSheet, services: FakeServices = FakeServices()) -> ScreenShareAutomation {
        let control = DeviceControl(touch: SheetTapper(sheet), services: services, geometry: { (Self.phone, .portrait) })
        var a = ScreenShareAutomation(control: control, openPicker: {}, readScreen: { await sheet.screen() },
                                      isStreaming: { false }, appInFront: { true })
        a.quickRetryInterval = .milliseconds(1)
        a.quickTapSettle = .zero
        // Generous: the retries stop as soon as a tap takes, and the suite runs beside CPU-heavy tests.
        a.quickRetryWindow = .seconds(3)
        return a
    }

    @Test func aTapThatTookIsNeverRepeated() async throws {
        let sheet = CountdownSheet(ignoredTaps: 0)
        let a = automation(sheet)
        try await a.control.tap(x: 196, y: 496)
        #expect(await a.confirmQuickTap(at: (196, 496)) == 0)
        #expect(await sheet.sharing)
        #expect(await sheet.taps == 1)
    }

    @Test func tapsAgainWhileTheSheetStillShowsStart() async throws {
        let sheet = CountdownSheet(ignoredTaps: 2)
        let a = automation(sheet)
        try await a.control.tap(x: 196, y: 496)
        #expect(await a.confirmQuickTap(at: (196, 496)) == 2)
        #expect(await sheet.sharing) // the third tap took, and nothing tapped Stop Sharing after it
        #expect(await sheet.taps == 3)
    }

    @Test func givesUpAfterTheWindow() async {
        let sheet = CountdownSheet(ignoredTaps: .max)
        var a = automation(sheet)
        a.quickRetryInterval = .milliseconds(20)
        a.quickRetryWindow = .milliseconds(100)
        let clock = ContinuousClock()
        let started = clock.now
        let retaps = await a.confirmQuickTap(at: (196, 496))
        #expect(retaps >= 1 && retaps <= 5)
        #expect(clock.now - started < .seconds(2)) // the 100 ms window, with room for a busy machine
    }

    @Test func knownUnlockedSkipsTheLockCheck() async {
        let services = FakeServices()
        await services.set(locked: true)
        var a = automation(CountdownSheet(ignoredTaps: 0), services: services)
        a.timeout = .milliseconds(20)
        a.pollInterval = .milliseconds(5)
        await #expect(throws: HubError.locked) { _ = try await a.start() }
        a.knownUnlocked = true
        do {
            _ = try await a.start()
            Issue.record("the picture never arrives here, so starting must fail")
        } catch {
            #expect(error as? HubError != .locked)
        }
    }
}
