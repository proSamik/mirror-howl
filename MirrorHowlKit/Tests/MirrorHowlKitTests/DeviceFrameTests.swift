import Foundation
import CoreGraphics
import Testing
@testable import MirrorHowlKit

@Suite("Device frame")
struct DeviceFrameTests {
    @Test func pictureOrientationOnLongEdgeIPads() {
        let m4 = "iPad16,3"
        // iPadOS 27 marks the picture "up"; in portrait it arrives upside down on long-edge iPads.
        #expect(DeviceFrame.pictureOrientation(tagged: .up, interface: .portrait, model: m4) == .down)
        #expect(DeviceFrame.pictureOrientation(tagged: .up, interface: .portraitUpsideDown, model: m4) == .down)
        #expect(DeviceFrame.pictureOrientation(tagged: .up, interface: .landscapeRight, model: m4) == .up)
        #expect(DeviceFrame.pictureOrientation(tagged: .up, interface: .landscapeLeft, model: m4) == .up)
        // A raw picture marked "left" in portrait shows upside down too: turn it the other way.
        #expect(DeviceFrame.pictureOrientation(tagged: .left, interface: .portrait, model: m4) == .right)
        #expect(DeviceFrame.pictureOrientation(tagged: .right, interface: .landscapeRight, model: m4) == .right)
        // An unknown interface, iPhones and short-edge iPads: as sent.
        #expect(DeviceFrame.pictureOrientation(tagged: .up, interface: nil, model: m4) == .up)
        #expect(DeviceFrame.pictureOrientation(tagged: .up, interface: .portrait, model: "iPhone17,3") == .up)
        #expect(DeviceFrame.pictureOrientation(tagged: .up, interface: .portrait, model: "iPad13,4") == .up)
    }

    @Test func cameraEdgeTable() {
        #expect(DeviceFrame.cameraEdge(model: "iPad16,3") == .longEdge) // the test iPad (iPad Pro M4)
        #expect(DeviceFrame.cameraEdge(model: "iPad16,6") == .longEdge)
        #expect(DeviceFrame.cameraEdge(model: "iPad14,8") == .longEdge)
        #expect(DeviceFrame.cameraEdge(model: "iPad13,18") == .longEdge)
        #expect(DeviceFrame.cameraEdge(model: "iPad16,1") == .shortEdge) // mini
        #expect(DeviceFrame.cameraEdge(model: "iPad13,4") == .shortEdge) // Pro 2021
        #expect(DeviceFrame.cameraEdge(model: "iPad8,1") == .shortEdge)
        #expect(DeviceFrame.cameraEdge(model: "iPad99,1") == nil)
        #expect(DeviceFrame.cameraEdge(model: "iPhone17,1") == nil)
        #expect(DeviceFrame.cameraEdge(model: "iPad") == nil)
    }

    @Test func uprightPointFollowsRotation() {
        let top = CGPoint(x: 0.5, y: 0)
        #expect(DeviceFrame.uprightPoint(top, orientation: .up) == top)
        #expect(DeviceFrame.uprightPoint(top, orientation: .down) == CGPoint(x: 0.5, y: 1))
        #expect(DeviceFrame.uprightPoint(top, orientation: .right) == CGPoint(x: 1, y: 0.5))
        #expect(DeviceFrame.uprightPoint(top, orientation: .left) == CGPoint(x: 0, y: 0.5))
        // A full turn of four quarter turns gets back to the start.
        var p = CGPoint(x: 0.2, y: 0.7)
        for _ in 0..<4 { p = DeviceFrame.uprightPoint(p, orientation: .right) }
        #expect(abs(p.x - 0.2) < 1e-9 && abs(p.y - 0.7) < 1e-9)
    }

    @Test func dotForModels() {
        #expect(DeviceFrame.cameraDot(model: "iPad16,3", orientation: .up) == CGPoint(x: 1, y: 0.5))
        // Long-edge camera turned up when the picture is rotated counter-clockwise.
        #expect(DeviceFrame.cameraDot(model: "iPad16,3", orientation: .left) == CGPoint(x: 0.5, y: 0))
        #expect(DeviceFrame.cameraDot(model: "unknown", orientation: .up) == nil)
        #expect(DeviceFrame.cornerRadius(shortSide: 970) > 17 && DeviceFrame.cornerRadius(shortSide: 970) < 19)
    }
}

@Suite("Device frame by interface orientation, and iPhone")
struct DeviceFrameInterfaceTests {
    @Test func iPadProM4DotFollowsTheRealOrientation() {
        // Seen on the device: SpringBoard says landscapeRight (3), the camera is at the top centre.
        #expect(DeviceFrame.cameraDot(model: "iPad16,3", interface: .landscapeRight) == CGPoint(x: 0.5, y: 0))
        #expect(DeviceFrame.cameraDot(model: "iPad16,3", interface: .landscapeLeft) == CGPoint(x: 0.5, y: 1))
        #expect(DeviceFrame.cameraDot(model: "iPad16,3", interface: .portrait) == CGPoint(x: 1, y: 0.5))
        #expect(DeviceFrame.cameraDot(model: "iPad16,3", interface: .portraitUpsideDown) == CGPoint(x: 0, y: 0.5))
    }

    @Test func shortEdgeIPadGoesToASideInLandscape() {
        #expect(DeviceFrame.cameraDot(model: "iPad13,4", interface: .portrait) == CGPoint(x: 0.5, y: 0))
        #expect(DeviceFrame.cameraDot(model: "iPad13,4", interface: .landscapeRight) == CGPoint(x: 0, y: 0.5))
        #expect(DeviceFrame.cameraDot(model: "iPad13,4", interface: .landscapeLeft) == CGPoint(x: 1, y: 0.5))
    }

    @Test func iPhoneCutouts() {
        #expect(DeviceFrame.cutout(model: "iPhone17,3") == .dynamicIsland) // iPhone 16 (test phone)
        #expect(DeviceFrame.cutout(model: "iPhone15,2") == .dynamicIsland) // 14 Pro
        #expect(DeviceFrame.cutout(model: "iPhone18,1") == .dynamicIsland)
        #expect(DeviceFrame.cutout(model: "iPhone17,5") == .notch) // 16e
        #expect(DeviceFrame.cutout(model: "iPhone14,7") == .notch) // 14
        #expect(DeviceFrame.cutout(model: "iPhone10,3") == .notch) // X
        #expect(DeviceFrame.cutout(model: "iPhone14,6") == nil) // SE 3
        #expect(DeviceFrame.cutout(model: "iPhone9,1") == nil)
        #expect(DeviceFrame.cutout(model: "iPad16,3") == nil)
        #expect(DeviceFrame.cameraDot(model: "iPhone17,3", interface: .portrait) == nil)
    }

    @Test func bannersClearTheCutout() {
        // Portrait iPhone 16: below the Dynamic Island (it ends at 0.0565 of the height), nothing on the sides.
        let portrait = DeviceFrame.cutoutClearance(model: "iPhone17,3", interface: .portrait)
        #expect(abs(portrait.top - 0.0565) < 1e-9)
        #expect(portrait.leading == 0 && portrait.trailing == 0 && portrait.bottom == 0)
        // Landscape: the island is at one side, so the banner keeps from that side only.
        for o in [InterfaceOrientation.landscapeLeft, .landscapeRight] {
            let c = DeviceFrame.cutoutClearance(model: "iPhone17,3", interface: o)
            #expect(c.top == 0 && c.bottom == 0)
            #expect((c.leading > 0) != (c.trailing > 0))
            #expect(max(c.leading, c.trailing) < 0.1)
        }
        // iPads and iPhones without a cutout: nothing.
        let none = DeviceFrame.cutoutClearance(model: "iPad16,3", interface: .portrait)
        #expect(none.top == 0 && none.leading == 0 && none.bottom == 0 && none.trailing == 0)
    }

    @Test func islandMovesToTheSideInLandscape() throws {
        let portrait = try #require(DeviceFrame.cutoutRect(model: "iPhone17,3", interface: .portrait))
        #expect(abs(portrait.midX - 0.5) < 1e-9 && portrait.minY < 0.05 && portrait.width > portrait.height)
        let land = try #require(DeviceFrame.cutoutRect(model: "iPhone17,3", interface: .landscapeRight))
        #expect(land.minX < 0.05 && abs(land.midY - 0.5) < 1e-9) // left edge, vertical pill
        let other = try #require(DeviceFrame.cutoutRect(model: "iPhone17,3", interface: .landscapeLeft))
        #expect(other.maxX > 0.95)
    }

    @Test func familyAndCorners() {
        #expect(DeviceFamily(model: "iPhone17,3") == .iphone)
        #expect(DeviceFamily(model: "iPad16,3") == .ipad)
        #expect(DeviceFamily.iphone.name == "iPhone" && DeviceFamily.ipad.symbol == "ipad")
        #expect(DeviceFrame.cornerRadius(shortSide: 393, family: .iphone) > 50)
        let info = DeviceInfo(deviceId: "d", name: "n", model: "iPhone17,3", systemName: "iOS", systemVersion: "27", screenWidthPoints: 393,
                              screenHeightPoints: 852, screenWidthPixels: 1179, screenHeightPixels: 2556, scale: 3, orientation: .up)
        #expect(info.family == .iphone)
    }

    @Test func iPhoneGestures() {
        let s = CGSizeValue(width: 393, height: 852)
        let sw = SystemGestures.appSwitcher(s)
        #expect(sw.first == .move(x: 196.5, y: 851, ms: 0))
        #expect(sw.contains(.move(x: 196.5, y: 852 * 0.6, ms: 250)) && sw.contains(.pause(ms: 350)))
        guard case .move(let cx, 2, 0) = SystemGestures.controlCenter(s, family: .iphone)[0] else { Issue.record("cc"); return }
        #expect(cx > 393 * 0.85)
        guard case .move(let nx, 2, 0) = SystemGestures.notificationCenter(s, family: .iphone)[0] else { Issue.record("nc"); return }
        #expect(nx < 393 / 2)
        // Landscape phone works from its own size.
        let l = CGSizeValue(width: 852, height: 393)
        #expect(SystemGestures.appSwitcher(l).first == .move(x: 426, y: 392, ms: 0))
    }
}

@Suite("Family in summaries")
struct FamilySummaryTests {
    @Test func iPhoneModelIsIPhoneWithoutTheField() throws {
        // Older apps send no deviceFamily: the model decides.
        let info = DeviceInfo(deviceId: "p", name: "iPhone", model: "iPhone17,3", systemName: "iOS", systemVersion: "27", screenWidthPoints: 393,
                              screenHeightPoints: 852, screenWidthPixels: 1179, screenHeightPixels: 2556, scale: 3, orientation: .up)
        #expect(info.deviceFamily == nil && info.family == .iphone)
        let decoded = try JSONDecoder().decode(DeviceInfo.self, from: JSONEncoder().encode(info))
        #expect(decoded.family == .iphone)
        let summary = DeviceSummary(id: "p", name: "iPhone", model: info.model, systemVersion: "27", screenStreaming: false, cameraStreaming: true,
                                    screenWidthPoints: 393, screenHeightPoints: 852, screenWidthPixels: 1179, screenHeightPixels: 2556,
                                    orientation: "up", controlReady: false, family: info.family.rawValue)
        #expect(JSONValue.from(summary)["family"] == "iphone")
    }

    @Test func instructionsGuardTheCamera() {
        #expect(AgentToolbox.instructions.contains("only when the user asked"))
    }
}

@Suite("Window shapes from the model table")
struct WindowShapeTests {
    @Test func iPhone16() throws {
        // Reported by the app (393 x 852): tall, matches the 1179 x 2556 panel.
        let r = try #require(DeviceScreens.windowScreen(model: "iPhone17,3", reported: CGSize(width: 393, height: 852), landscape: nil))
        #expect(r.points == CGSize(width: 393, height: 852) && !r.shapeMismatch && r.source == .reported)
        #expect(DeviceScreens.nativePixels(model: "iPhone17,3") == CGSize(width: 1179, height: 2556))
        // Nothing reported yet: the table.
        let t = try #require(DeviceScreens.windowScreen(model: "iPhone17,3", reported: nil, landscape: nil))
        #expect(t.points == CGSize(width: 393, height: 852) && t.source == .table)
        #expect(DeviceScreens.windowContentSize(screen: t.points, zoom: 1, bezel: 7, strip: 28) == CGSize(width: 407, height: 894))
        // A camera-shaped size (720 x 1280) would be flagged, which is why the Mac never passes one.
        #expect(DeviceScreens.windowScreen(model: "iPhone17,3", reported: CGSize(width: 720, height: 1280), landscape: false)?.shapeMismatch == true)
        #expect(DeviceScreens.portraitPoints(model: "iPhone17,2") == CGSize(width: 440, height: 956))
    }

    @Test func iPadProM4MoreSpaceAndStandard() throws {
        #expect(DeviceScreens.nativePixels(model: "iPad16,3") == CGSize(width: 1668, height: 2420))
        // More Space (what this iPad reports): 1408 x 970 in landscape, same shape as the panel.
        let more = try #require(DeviceScreens.windowScreen(model: "iPad16,3", reported: CGSize(width: 1408, height: 970), landscape: true))
        #expect(more.points == CGSize(width: 1408, height: 970) && !more.shapeMismatch)
        #expect(DeviceScreens.windowContentSize(screen: more.points, zoom: 1, bezel: 7, strip: 28) == CGSize(width: 1422, height: 1012))
        // Standard zoom: 834 x 1210 portrait, also 1210 x 834 in landscape.
        let std = try #require(DeviceScreens.windowScreen(model: "iPad16,3", reported: CGSize(width: 834, height: 1210), landscape: nil))
        #expect(std.points == CGSize(width: 834, height: 1210) && !std.shapeMismatch)
        #expect(DeviceScreens.windowScreen(model: "iPad16,3", reported: CGSize(width: 834, height: 1210), landscape: true)?.points == CGSize(width: 1210, height: 834))
        // Nothing reported: the table, turned by the orientation.
        #expect(DeviceScreens.windowScreen(model: "iPad16,3", reported: nil, landscape: true)?.points == CGSize(width: 1210, height: 834))
        // Unknown model: whatever is reported, else nothing.
        #expect(DeviceScreens.windowScreen(model: "iPad99,9", reported: CGSize(width: 800, height: 600), landscape: nil)?.points == CGSize(width: 800, height: 600))
        #expect(DeviceScreens.windowScreen(model: "iPad99,9", reported: nil, landscape: nil) == nil)
    }
}

@Suite("Where a sent file is saved")
struct SavedFileLocationTests {
    @Test func appleAndAndroid() {
        #expect(DeviceFamily.ipad.savedFileLocation("a.txt") == "It is in Files, On My iPad, Mirror Howl, Received, as a.txt.")
        #expect(DeviceFamily.iphone.savedFileLocation("a.txt") == "It is in Files, On My iPhone, Mirror Howl, Received, as a.txt.")
        #expect(DeviceFamily.android.savedFileLocation("a (1).txt")
                == "It is in Download/Mirror Howl, as a (1).txt, and in the Received list of the Mirror Howl app.")
    }
}
