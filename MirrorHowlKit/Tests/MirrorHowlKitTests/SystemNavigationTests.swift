import CoreGraphics
import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("System navigation gestures")
struct SystemNavigationTests {
    let landscape = CGSizeValue(width: 1408, height: 970)
    let portrait = CGSizeValue(width: 970, height: 1408)

    @Test func appSwitcherUsesTheScreenAsHeld() {
        #expect(SystemGestures.appSwitcher(landscape) == [
            .move(x: 704, y: 969, ms: 0), .down, .move(x: 704, y: 970 * 0.6, ms: 250), .pause(ms: 350), .up,
        ])
        guard case .move(let x, let y, _) = SystemGestures.appSwitcher(portrait)[0] else { Issue.record("move"); return }
        #expect(x == 485 && y == 1407)
    }

    @Test func controlCenterNotificationCenterSpotlight() {
        #expect(SystemGestures.controlCenter(landscape) == [.move(x: 1350, y: 2, ms: 0), .down, .move(x: 1350, y: 450, ms: 200), .up])
        #expect(SystemGestures.notificationCenter(landscape) == [.move(x: 1408 * 0.3, y: 2, ms: 0), .down, .move(x: 1408 * 0.3, y: 450, ms: 200), .up])
        #expect(SystemGestures.spotlight(landscape) == [.move(x: 704, y: 970 * 0.35, ms: 0), .down, .move(x: 704, y: 970 * 0.6, ms: 200), .up])
        // A short screen never swipes past its bottom.
        guard case .move(_, let y, _) = SystemGestures.controlCenter(CGSizeValue(width: 400, height: 300))[2] else { Issue.record("move"); return }
        #expect(y == 299)
    }

    @Test func systemActionToolRunsGestures() async {
        let hub = OneDeviceHub(size: landscape, orientation: .landscapeRight)
        let box = AgentToolbox(hub: hub, settleDelay: .zero)
        #expect(await box.call("system_action", arguments: ["action": "lock"]).isError == false)
        #expect(await box.call("system_action", arguments: ["action": "control_center"]).isError == false)
        #expect(await box.call("system_action", arguments: ["action": "fly"]).isError)
        #expect(await box.call("press_shortcut", arguments: ["key": "h", "modifiers": ["command"]]).isError == false)
        #expect(await box.call("press_shortcut", arguments: ["key": "h", "modifiers": ["hyper"]]).isError)
        let log = await hub.injector.log
        #expect(log[0] == "button lock")
        // The top edge as held is the panel's right edge in landscapeRight.
        #expect(log[1].hasPrefix("path ") && log[1].hasSuffix("edge 4"))
        #expect(log[2] == "keys 1")
        #expect(await hub.injector.strokes == [KeyStroke(usage: 0x0B, modifiers: [0xE3])])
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

@Suite("Screenshots")
struct ScreenshotTests {
    @Test func sourceText() {
        #expect(Screenshot(png: Data(), source: .device(streamAgeSeconds: 12.25)).sourceText == "Screenshot from the device's screen capture (the live stream was 12.2 s old).")
        #expect(Screenshot(png: Data(), source: .device(streamAgeSeconds: nil)).sourceText == "Screenshot from the device's screen capture (no live stream).")
    }

    @Test func scalesDevicePNGs() throws {
        let ctx = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let png = try #require(FrameImageEncoder.encode(ctx.makeImage()!, format: .png))
        let small = try #require(FrameImageEncoder.scaledPNG(png, maxWidth: 100))
        #expect(FrameImageEncoder.pixelSize(of: small)! == (100, 75))
        #expect(FrameImageEncoder.pixelSize(of: FrameImageEncoder.scaledPNG(png, maxWidth: 1000)!)! == (400, 300))
    }
}

@Suite("Fast paths")
struct FastPathTests {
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
