import CoreGraphics
import Foundation
import Testing
@testable import MirrorKit

@Suite("System navigation gestures")
struct SystemNavigationTests {
    let landscape = CGSizeValue(width: 1408, height: 970)
    let portrait = CGSizeValue(width: 970, height: 1408)

    @Test func appSwitcherMatchesTheVerifiedGesture() {
        #expect(SystemGestures.appSwitcher(landscape) == [
            .move(x: 704, y: 969, ms: 0), .down, .move(x: 704, y: 880, ms: 250), .move(x: 704, y: 970 * 0.64, ms: 700), .pause(ms: 1000), .up,
        ])
        // Portrait uses the portrait size.
        guard case .move(let x, let y, _) = SystemGestures.appSwitcher(portrait)[0] else { Issue.record("move"); return }
        #expect(x == 485 && y == 1407)
    }

    @Test func controlCenterNotificationCenterSpotlight() {
        #expect(SystemGestures.controlCenter(landscape) == [.move(x: 1350, y: 2, ms: 0), .down, .move(x: 1350, y: 450, ms: 300), .up])
        #expect(SystemGestures.notificationCenter(landscape) == [.move(x: 1408 * 0.3, y: 2, ms: 0), .down, .move(x: 1408 * 0.3, y: 450, ms: 300), .up])
        #expect(SystemGestures.spotlight(landscape) == [.move(x: 704, y: 970 * 0.35, ms: 0), .down, .move(x: 704, y: 970 * 0.6, ms: 250), .up])
        // A short screen never swipes past its bottom.
        guard case .move(_, let y, _) = SystemGestures.controlCenter(CGSizeValue(width: 400, height: 300))[2] else { Issue.record("move"); return }
        #expect(y == 299)
    }

    @Test func actionsBodyIsW3CTouch() {
        let body = SystemGestures.actionsBody([.move(x: 1, y: 2, ms: 0), .down, .pause(ms: 5), .up])
        #expect(body.encodedString() == #"{"actions":[{"actions":[{"duration":0,"type":"pointerMove","x":1,"y":2},{"button":0,"type":"pointerDown"},{"duration":5,"type":"pause"},{"button":0,"type":"pointerUp"}],"id":"finger1","parameters":{"pointerType":"touch"},"type":"pointer"}]}"#)
    }

    @Test func modifierFlagsMatchXCUIKeyModifierFlags() {
        #expect(KeyModifier.flags([.command]) == 16)
        #expect(KeyModifier.flags([.command, .shift]) == 18)
        #expect(KeyModifier.flags([]) == 0)
    }

    @Test func systemActionToolRunsGestures() async {
        let bridge = RecordingBridge()
        await bridge.set(window: landscape, orientation: .landscapeRight)
        let box = AgentToolbox(hub: OneDeviceHub(bridge: bridge), settleDelay: .zero)
        #expect(await box.call("system_action", arguments: ["action": "lock"]).isError == false)
        #expect(await box.call("system_action", arguments: ["action": "control_center"]).isError == false)
        #expect(await box.call("system_action", arguments: ["action": "fly"]).isError)
        #expect(await box.call("press_shortcut", arguments: ["key": "h", "modifiers": ["command"]]).isError == false)
        #expect(await box.call("press_shortcut", arguments: ["key": "h", "modifiers": ["hyper"]]).isError)
        let calls = await bridge.calls
        #expect(calls[0] == "lock")
        #expect(calls[1].hasPrefix("actions ") && calls[1].contains("\"x\":1350"))
        #expect(calls[2] == "shortcut h 16")
    }
}

@Suite("Pending replies")
@MainActor
struct PendingRepliesTests {
    @Test func resolvesTimesOutAndReplaces() async throws {
        let pending = PendingReplies<Int>()
        async let a = pending.wait(1, timeout: .seconds(5), timeoutError: HubError("timeout"))
        try await Task.sleep(for: .milliseconds(20))
        pending.resolve(1, 42)
        #expect(try await a == 42)

        await #expect(throws: HubError.self) { try await pending.wait(2, timeout: .milliseconds(20), timeoutError: HubError("timeout")) }
        #expect(pending.count == 0)

        // An old wait's timeout must not fail a newer wait on the same key.
        async let old: Int? = try? pending.wait(3, timeout: .milliseconds(30), timeoutError: HubError("old"))
        try await Task.sleep(for: .milliseconds(10))
        async let new = pending.wait(3, timeout: .seconds(5), timeoutError: HubError("new"))
        try await Task.sleep(for: .milliseconds(60))
        pending.resolve(3, 7)
        #expect(await old == nil)
        #expect(try await new == 7)
    }
}

@Suite("App Switcher retry and stale screenshots")
struct SwitcherAndScreenshotTests {
    static func homeScreen() -> JSONValue {
        ["type": "Application", "rect": ["x": 0, "y": 0, "width": 1408, "height": 970], "children": .array((0..<6).map { i in
            ["type": "Icon", "label": .string("App \(i)"), "rect": ["x": .int(100 * i + 10), "y": 100, "width": 80, "height": 80]]
        })]
    }

    static func switcher() -> JSONValue {
        ["type": "Application", "rect": ["x": 0, "y": 0, "width": 1408, "height": 970], "children": [
            ["type": "Other", "label": "Safari", "rect": ["x": 200, "y": 200, "width": 400, "height": 300]],
        ]]
    }

    @Test func retriesWhenTheFirstSwipeLeavesTheHomeScreen() async throws {
        let bridge = RecordingBridge()
        await bridge.set(window: CGSizeValue(width: 1408, height: 970), orientation: .landscapeRight)
        await bridge.set(active: ScreenShareAutomation.springboard)
        await bridge.set(tree: Self.homeScreen())
        let attempts = Flag2()
        // The first swipe does nothing; the second opens the switcher.
        await bridge.set(onCall: { call, b in
            guard call.hasPrefix("actions ") else { return }
            if await attempts.next() == 2 { await b.set(tree: Self.switcher()) }
        })
        let message = try await SystemGestures.perform(.appSwitcher, bridge: bridge, verify: true, verifyDelay: .zero)
        #expect(message == "App Switcher opened (second try).")
        let calls = await bridge.calls
        #expect(calls.count == 2)
        // The retry holds 1.3 s and stops at 60% of the height.
        #expect(calls[1].contains("\"duration\":1300") && calls[1].contains("\"y\":582"))
    }

    @Test func noRetryWhenItOpens() async throws {
        let bridge = RecordingBridge()
        await bridge.set(window: CGSizeValue(width: 1408, height: 970), orientation: .landscapeRight)
        await bridge.set(active: ScreenShareAutomation.springboard)
        await bridge.set(onCall: { call, b in if call.hasPrefix("actions ") { await b.set(tree: Self.switcher()) } })
        #expect(try await SystemGestures.perform(.appSwitcher, bridge: bridge, verify: true, verifyDelay: .zero) == "App Switcher opened.")
        #expect(await bridge.calls.count == 1)
    }

    @Test func reportsFailureAfterTwoTries() async throws {
        let bridge = RecordingBridge()
        await bridge.set(window: CGSizeValue(width: 1408, height: 970), orientation: .landscapeRight)
        await bridge.set(active: ScreenShareAutomation.springboard)
        await bridge.set(tree: Self.homeScreen())
        let message = try await SystemGestures.perform(.appSwitcher, bridge: bridge, verify: true, verifyDelay: .zero)
        #expect(message.contains("did not open"))
    }

    @Test func staleRules() {
        #expect(!Screenshot.streamIsStale(frameAge: 0.2, sinceSystemAction: nil))
        #expect(Screenshot.streamIsStale(frameAge: 1.5, sinceSystemAction: nil))
        // A system action 0.5 s ago, last frame 0.8 s old: no frame since the action.
        #expect(Screenshot.streamIsStale(frameAge: 0.8, sinceSystemAction: 0.5))
        // A frame arrived after the action.
        #expect(!Screenshot.streamIsStale(frameAge: 0.2, sinceSystemAction: 0.5))
        #expect(Screenshot(png: Data(), source: .agentBridge(streamAgeSeconds: 2.25)).sourceText == "Screenshot from the Agent Bridge (the live stream was 2.2 s old).")
    }

    @Test func scalesBridgePNGs() throws {
        let ctx = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let png = try #require(FrameImageEncoder.encode(ctx.makeImage()!, format: .png))
        let small = try #require(FrameImageEncoder.scaledPNG(png, maxWidth: 100))
        #expect(FrameImageEncoder.pixelSize(of: small)! == (100, 75))
        #expect(FrameImageEncoder.pixelSize(of: FrameImageEncoder.scaledPNG(png, maxWidth: 1000)!)! == (400, 300))
    }
}

actor Flag2 {
    var n = 0
    func next() -> Int { n += 1; return n }
}

@Suite("Fast paths")
struct FastPathTests {
    @Test func appSwitcherDoesNotReadTheTreeByDefault() async throws {
        let bridge = RecordingBridge()
        await bridge.set(window: CGSizeValue(width: 1408, height: 970), orientation: .landscapeRight)
        #expect(try await SystemGestures.perform(.appSwitcher, bridge: bridge) == "App Switcher gesture sent.")
        #expect(await bridge.calls.count == 1)
    }

    @Test func hevcConfigRoundTripsAndOldConfigsStillRead() throws {
        let c = VideoConfig(width: 2420, height: 1668, parameterSets: [Data([0x40, 1]), Data([0x42, 2]), Data([0x44, 3])], codec: .hevc)
        #expect(try VideoConfig(decoding: c.encoded()) == c)
        // A config without the codec byte (older sender) reads as H.264.
        let old = VideoConfig(width: 10, height: 20, parameterSets: [Data([0x67]), Data([0x68])])
        #expect(try VideoConfig(decoding: old.encoded().dropLast()).codec == .h264)
    }

    @Test func sensorPointFollowsTheConnectionRotation() {
        let p = CameraSettings.PointValue(x: 0.2, y: 0.3)
        #expect(CameraGeometry.sensorPoint(fromPicture: p, rotationAngle: 0) == .init(x: 0.2, y: 0.3))
        #expect(CameraGeometry.sensorPoint(fromPicture: p, rotationAngle: 90) == .init(x: 0.3, y: 0.8))
        #expect(CameraGeometry.sensorPoint(fromPicture: p, rotationAngle: 180) == .init(x: 0.8, y: 0.7))
        #expect(CameraGeometry.sensorPoint(fromPicture: p, rotationAngle: 270) == .init(x: 0.7, y: 0.2))
    }
}
