import Foundation
import Testing
@testable import MirrorHowlKit

/// An Android phone as DeviceControl sees it: its accessibility service, no CoreDevice services.
actor FakeAndroidPhone: TouchInjector {
    nonisolated let injectorName = "accessibility (Android)"
    var ready: Bool
    var actions: [String] = []
    init(ready: Bool) { self.ready = ready }
    func isReady() async -> Bool { ready }
    func tap(nx: Double, ny: Double, hold: Double) async throws { actions.append("tap") }
    func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws {}
    func button(_ name: HIDButton, hold: Double) async throws {}
    func keys(_ strokes: [KeyStroke]) async throws {}
    func globalAction(_ action: String) async throws -> Bool { actions.append(action); return true }
}

@Suite("Android launch_app")
struct AndroidLaunchAppTests {
    func control(_ phone: FakeAndroidPhone) -> DeviceControl {
        DeviceControl(touch: phone, services: nil, geometry: { (CGSizeValue(width: 400, height: 800), .portrait) },
                      notReady: { "Control is off on realme." })
    }

    /// The bug: launch_app went to the CoreDevice services, which Android does not have, and said "Control is off"
    /// while taps worked. Now it goes the same way as taps: the phone's accessibility service opens the app.
    @Test func launchAppUsesTheSamePathAsTaps() async throws {
        let phone = FakeAndroidPhone(ready: true)
        let c = control(phone)
        try await c.tap(x: 10, y: 10)
        try await c.launchApp(bundleId: "com.android.settings")
        #expect(await phone.actions == ["tap", "openApp:com.android.settings"])
    }

    @Test func withControlOffBothSayControlIsOff() async {
        let c = control(FakeAndroidPhone(ready: false))
        await #expect(throws: HubError("Control is off on realme.")) { try await c.tap(x: 1, y: 1) }
        await #expect(throws: HubError("Control is off on realme.")) { try await c.launchApp(bundleId: "com.android.settings") }
    }

    /// What Android has no service for says so, not that control is off.
    @Test func servicesAndroidLacksAreNamed() async {
        let c = control(FakeAndroidPhone(ready: true))
        await #expect(throws: HubError("Listing apps isn't available on this device.")) { _ = try await c.installedApps() }
        await #expect(throws: HubError("The clipboard isn't available on this device.")) { _ = try await c.clipboardText() }
    }
}

@Suite("Android rotate")
struct AndroidRotateTests {
    @Test func rotateIsAGlobalAction() async throws {
        let phone = FakeAndroidPhone(ready: true)
        let c = DeviceControl(touch: phone, services: nil, geometry: { (CGSizeValue(width: 400, height: 800), .portrait) })
        // The strip's Rotate flips portrait and landscape; the phone works out which way from how it is held.
        #expect(try await c.rotate(to: nil) == .rotated(.landscapeRight))
        #expect(try await c.rotate(to: .landscapeLeft) == .rotated(.landscapeLeft))
        #expect(try await c.rotate(to: .portrait) == .unchanged(.portrait))
        #expect(await phone.actions == ["rotate", "rotate:landscapeLeft"])
        #expect(try await c.orientation() == .portrait)
        #expect(AndroidInjector.rotateAction(.portraitUpsideDown) == "rotate:portraitUpsideDown")
    }

    @Test func controlOffSaysSo() async {
        let c = DeviceControl(touch: FakeAndroidPhone(ready: false), services: nil, geometry: { (CGSizeValue(width: 400, height: 800), .portrait) },
                              notReady: { "Control is off on realme." })
        await #expect(throws: HubError("Control is off on realme.")) { _ = try await c.rotate(to: nil) }
    }
}
