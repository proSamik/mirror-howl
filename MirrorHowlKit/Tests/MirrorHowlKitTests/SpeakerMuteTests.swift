import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Device speaker muted while the Mac plays")
struct SpeakerMuteTests {
    @Test func mutesThenPutsTheExactLevelBack() {
        var m = SpeakerMute()
        #expect(m.next(silent: true, volume: nil) == .none) // no level known yet: nothing to put back later, so wait
        #expect(m.next(silent: true, volume: 15.0 / 16) == .down(16))
        #expect(m.saved == 15.0 / 16 && m.silentConfirmed)
        #expect(m.next(silent: true, volume: nil) == .none) // no new report: stays silent, nothing pressed again
        // Sharing ends: nothing reports now, the device was left at 0.
        #expect(m.next(silent: false, volume: nil) == .up(15))
        #expect(!m.isActive)
        #expect(m.next(silent: false, volume: nil) == .none)
    }

    @Test func alreadySilentNeedsNothing() {
        var m = SpeakerMute()
        #expect(m.next(silent: true, volume: 0) == .none)
        #expect(m.next(silent: false, volume: nil) == .none)
    }

    @Test func thePersonTurningItUpIsRespected() {
        var m = SpeakerMute()
        _ = m.next(silent: true, volume: 0.5)
        // The person opened the app and turned the volume up: the app reports it.
        #expect(m.next(silent: true, volume: 0.25) == .none && m.personTookOver)
        #expect(m.next(silent: true, volume: 0.25) == .none) // not pressed down again
        #expect(m.next(silent: false, volume: nil) == .none) // their level stays
        #expect(!m.isActive)
    }

    @Test func putsBackFromAReportedLevel() {
        var m = SpeakerMute()
        _ = m.next(silent: true, volume: 1)
        // The Mac turns its sound off while sharing goes on and the app reports 0 (it is in front).
        #expect(m.next(silent: false, volume: 0) == .up(16))
    }

    @Test func survivesARestartAndPutsBackOnTheNextConnect() throws {
        var m = SpeakerMute()
        _ = m.next(silent: true, volume: 0.75)
        let stored = try JSONEncoder().encode(m)
        var again = try JSONDecoder().decode(SpeakerMute.self, from: stored)
        #expect(again.next(silent: false, volume: nil) == .up(12))
        // A level between two steps comes back to the nearest step.
        var slider = SpeakerMute()
        _ = slider.next(silent: true, volume: 0.73)
        #expect(slider.next(silent: false, volume: nil) == .up(12))
    }
}
