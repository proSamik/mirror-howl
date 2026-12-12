import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Deadline")
struct DeadlineTests {
    struct Late: Error {}

    @Test func returnsTheResultInTime() async throws {
        let value = try await Deadline.run(seconds: 2, timeoutError: Late()) { 42 }
        #expect(value == 42)
    }

    @Test func timesOutEvenWhenTheWorkIgnoresCancellation() async {
        let start = ContinuousClock.now
        await #expect(throws: Late.self) {
            try await Deadline.run(seconds: 0.2, timeoutError: Late()) {
                // A step that never notices cancellation, like a request with no answer.
                for _ in 0..<30 { try? await Task.sleep(for: .milliseconds(100)) }
                return 1
            }
        }
        #expect(ContinuousClock.now - start < .seconds(1.5))
    }

    @Test func passesErrorsThrough() async {
        await #expect(throws: Late.self) { try await Deadline.run(seconds: 2, timeoutError: CancellationError()) { () -> Int in throw Late() } }
    }
}

@Suite("Device window shortcuts")
struct DeviceShortcutTests {
    @Test func uniqueAndClearOfTheSystem() {
        let keys = DeviceShortcut.allCases.map(\.key)
        #expect(Set(keys).count == keys.count)
        #expect(keys.allSatisfy { !DeviceShortcut.reserved.contains($0) })
        #expect(DeviceShortcut.home.help == "Home Screen  ⌃⌘H")
        // Every toolbar button has one (Record's is Shift-Command-R, as agreed for recording; Sound is a click).
        #expect(StripLayout.Item.allCases.filter { $0 != .record && $0 != .sound }.allSatisfy { DeviceShortcut(rawValue: $0.rawValue) != nil })
    }
}
