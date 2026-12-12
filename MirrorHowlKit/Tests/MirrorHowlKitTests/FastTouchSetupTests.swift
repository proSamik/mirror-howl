import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Set Up Fast Touch checklist")
struct FastTouchSetupTests {
    func states(_ s: FastTouchSetup) -> [FastTouchSetup.State] { s.steps.map(\.state) }

    @Test func readyTicksEveryStep() {
        let s = FastTouchSetup(FastTouchFacts(family: .ipad, ready: true, status: "Fast touch (CoreDevice)"))
        #expect(s.isReady)
        #expect(states(s) == [.done, .done, .done, .done])
        #expect(s.missing.isEmpty)
        #expect(s.bannerText == "Fast touch is ready.")
    }

    @Test func nothingKnownYetSaysConnecting() {
        let s = FastTouchSetup(FastTouchFacts(family: .iphone, status: "Looking for iPhone"))
        #expect(states(s) == [.unknown, .unknown, .unknown, .missing])
        #expect(s.missing.map(\.kind) == [.ready])
        #expect(s.bannerText == "Fast touch is connecting to this iPhone.")
        #expect(s.agentMessage.hasPrefix("Control needs fast touch on iPhone: Fast touch isn't connected: Looking for iPhone."))
    }

    @Test func developerModeOff() {
        let s = FastTouchSetup(FastTouchFacts(family: .ipad, paired: true, developerMode: .off, osVersion: "27.2.1", status: "Not set up"))
        #expect(states(s) == [.done, .missing, .done, .missing])
        #expect(s.missing.map(\.kind) == [.developerMode]) // the ready step is explained by Developer Mode
        #expect(s.bannerText == "To control this iPad, turn on Developer Mode on it.")
        #expect(s.agentMessage == "Control needs fast touch on iPad: Developer Mode is off. Turn it on in Settings, Privacy & Security, Developer Mode, then restart the iPad and tap Turn On. Screenshots and get_ui_tree still work.")
        #expect(s.steps[1].fix.contains("Settings, Privacy & Security, Developer Mode"))
        #expect(s.steps[1].fix.contains("connected to a Mac once"))
    }

    @Test func notPairedAlsoMentionsDeveloperMode() {
        let s = FastTouchSetup(FastTouchFacts(family: .iphone, paired: false, osVersion: "27.0"))
        #expect(states(s) == [.missing, .unknown, .done, .missing])
        #expect(s.agentMessage.contains("Connect the iPhone to this Mac with a cable once and tap Trust on it."))
        #expect(s.agentMessage.contains("Then turn on Developer Mode"))
        #expect(s.bannerText.contains("tap Trust, then turn on Developer Mode"))
    }

    @Test func oldSystem() {
        let s = FastTouchSetup(FastTouchFacts(family: .iphone, paired: true, developerMode: .on, osVersion: "26.4"))
        #expect(states(s) == [.done, .done, .missing, .missing])
        #expect(s.steps[2].title == "iOS 27 or later")
        #expect(s.steps[2].fix.contains("It has iOS 26.4."))
        #expect(s.agentMessage.contains("The iPhone has iOS 26.4; fast touch needs iOS 27 or later"))
    }

    @Test func everythingFineButStillConnecting() {
        let s = FastTouchSetup(FastTouchFacts(family: .ipad, paired: true, developerMode: .on, osVersion: "27.2", status: "Connecting to iPad"))
        #expect(states(s) == [.done, .done, .done, .missing])
        #expect(s.steps[3].fix == "Connecting to iPad")
        #expect(s.agentMessage.contains("Fast touch isn't connected: Connecting to iPad. Try again in a few seconds"))
    }

    @Test func severalMissingAreAllListed() {
        let s = FastTouchSetup(FastTouchFacts(family: .ipad, paired: true, developerMode: .off, osVersion: "26.1"))
        #expect(s.missing.map(\.kind) == [.developerMode, .osVersion])
        #expect(s.agentMessage.contains("Developer Mode is off."))
        #expect(s.agentMessage.contains("iPadOS 26.1"))
    }

    @Test func testOverridesForceSteps() {
        let real = FastTouchFacts(family: .ipad, paired: true, developerMode: .on, osVersion: "27.2.1", ready: true, status: "Fast touch (CoreDevice)")
        #expect(real.forcing(nil) == real)
        #expect(real.forcing("") == real)
        let off = FastTouchSetup(real.forcing("devmode"))
        #expect(!off.isReady)
        #expect(off.missing.map(\.kind) == [.developerMode])
        let unpaired = FastTouchSetup(real.forcing("pair"))
        #expect(unpaired.missing.map(\.kind) == [.paired])
        let connecting = FastTouchSetup(real.forcing("ready"))
        #expect(connecting.missing.map(\.kind) == [.ready])
        #expect(FastTouchSetup(real.forcing("os, devmode")).missing.map(\.kind) == [.developerMode, .osVersion])
    }

    @Test func noMiddleDotsInAnyText() {
        let all = [FastTouchFacts(family: .ipad, paired: false), FastTouchFacts(family: .iphone, paired: true, developerMode: .off, osVersion: "26.0")]
        for f in all {
            let s = FastTouchSetup(f)
            let text = ([s.bannerText, s.agentMessage] + s.steps.flatMap { [$0.title, $0.fix] }).joined()
            #expect(!text.contains("·"))
        }
    }
}
