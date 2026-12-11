import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Connection liveness")
struct LivenessTests {
    let t0 = Date(timeIntervalSince1970: 1000)

    /// Ticks every second from `from` to `to` (inclusive); returns the first second that called it dead.
    func firstDead(_ l: inout Liveness, from: Int, to: Int) -> Int? {
        for s in from...to where l.tick(at: t0 + Double(s)) { return s }
        return nil
    }

    @Test func pingsEveryTwoSecondsKeepItAlive() {
        var l = Liveness(now: t0)
        for s in 1...60 {
            if s % 2 == 0 { l.heard(at: t0 + Double(s)) }
            let r1 = l.tick(at: t0 + Double(s))
            #expect(!r1)
        }
    }

    /// The bug: after the Mac relaunched the device showed "connected" for minutes. Now silence ends it in 8 s.
    @Test func silenceEndsItWithinSeconds() {
        var l = Liveness(now: t0)
        l.heard(at: t0)
        #expect(firstDead(&l, from: 1, to: 60) == 8)
    }

    @Test func aQuickCheckEndsASilentConnectionSooner() {
        var l = Liveness(now: t0)
        l.heard(at: t0)
        let r2 = l.tick(at: t0 + 1)
        #expect(!r2)
        let r3 = l.startCheck(at: t0 + 1)
        #expect(r3)
        let r4 = l.startCheck(at: t0 + 1.5)
        #expect(!r4) // one at a time
        #expect(firstDead(&l, from: 2, to: 10) == 4)
    }

    @Test func anAnswerEndsTheCheck() {
        var l = Liveness(now: t0)
        let r5 = l.startCheck(at: t0)
        #expect(r5)
        l.heard(at: t0 + 0.2)
        #expect(firstDead(&l, from: 1, to: 6) == nil)
    }

    @Test func timeSpentSuspendedDoesNotCount() {
        var l = Liveness(now: t0)
        l.heard(at: t0)
        let r6 = l.tick(at: t0 + 1)
        #expect(!r6)
        // No tick for 5 minutes (the app was suspended): a fresh window, not an instant reconnect.
        let r7 = l.tick(at: t0 + 300)
        #expect(!r7)
        #expect(firstDead(&l, from: 301, to: 320) == 308)
    }
}
