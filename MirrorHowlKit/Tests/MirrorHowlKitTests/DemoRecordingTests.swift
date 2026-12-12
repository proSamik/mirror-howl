import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import MirrorHowlKit

private let iPadLook = DemoDeviceLook(family: .ipad, screenPoints: CGSize(width: 834, height: 1210), cornerRadius: 18, bezel: 14,
                                      cameraDot: CGPoint(x: 1, y: 0.5))

@Test func demoCanvasFitsTheDeviceWithAMargin() {
    let canvas = DemoLayout.canvas(for: iPadLook, pixelsPerPoint: 2)
    #expect(Int(canvas.width) % 2 == 0 && Int(canvas.height) % 2 == 0)
    #expect(max(canvas.width, canvas.height) <= 2560)
    let l = DemoLayout(look: iPadLook, canvas: canvas)
    // Centred, inside the canvas, rim of 14 pt on every side.
    #expect(l.outer.minX >= 0 && l.outer.maxX <= canvas.width && l.outer.minY >= 0 && l.outer.maxY <= canvas.height)
    #expect(abs(l.outer.midX - canvas.width / 2) < 0.5 && abs(l.outer.midY - canvas.height / 2) < 0.5)
    #expect(abs((l.screen.minX - l.outer.minX) - 14 * l.scale) < 0.01)
    #expect(abs(l.screen.width / l.screen.height - 834.0 / 1210) < 0.001)
    #expect(abs(l.outerRadius - 32 * l.scale) < 0.01)
}

@Test func demoCanvasIsCappedAndATurnedDeviceStillFits() {
    let big = DemoLayout.canvas(for: iPadLook, pixelsPerPoint: 3, maxLongEdge: 1920)
    #expect(max(big.width, big.height) <= 1920)
    // The device turned during the recording: the canvas stays, the device shrinks to fit.
    var turned = iPadLook
    turned.screenPoints = CGSize(width: 1210, height: 834)
    let l = DemoLayout(look: turned, canvas: big)
    #expect(l.outer.width <= big.width && l.outer.height <= big.height)
    #expect(l.screen.width > l.screen.height)
}

@Test func demoPointsMapIntoTheScreen() {
    let l = DemoLayout(look: iPadLook, canvas: CGSize(width: 1000, height: 1400))
    #expect(l.canvasPoint(points: .zero, screenPoints: iPadLook.screenPoints) == l.screen.origin)
    let c = l.canvasPoint(points: CGPoint(x: 417, y: 605), screenPoints: iPadLook.screenPoints)
    #expect(abs(c.x - l.screen.midX) < 0.01 && abs(c.y - l.screen.midY) < 0.01)
    #expect(l.canvasPoint(unit: CGPoint(x: 1, y: 1)) == CGPoint(x: l.screen.maxX, y: l.screen.maxY))
}

@Test func demoLookFromDeviceInfo() {
    var info = DeviceInfo(deviceId: "x", name: "Phone", model: "iPhone17,3", systemName: "iOS", systemVersion: "26", screenWidthPoints: 393,
                          screenHeightPoints: 852, screenWidthPixels: 1179, screenHeightPixels: 2556, scale: 3, orientation: .up,
                          deviceFamily: .iphone, displayCornerRadius: 55)
    let look = DemoDeviceLook.from(info: info, uprightPoints: CGSize(width: 393, height: 852), interface: .portrait)
    #expect(look.bezel == 8 && look.cornerRadius == 55)
    #expect(look.cutouts.count == 1 && look.cutouts[0].style == .capsule)
    #expect(look.cameraDot == nil)
    info.deviceFamily = .android
    info.model = "RMX3360"
    info.cornerRadii = [30, 30, 30, 30]
    info.cutout = DisplayCutout(rects: [[0.45, 0, 0.1, 0.03]])
    let android = DemoDeviceLook.from(info: info, uprightPoints: CGSize(width: 393, height: 852), interface: .portrait)
    #expect(android.cornerRadius == 30)
    #expect(android.cutouts == [.init(rect: CGRect(x: 0.45, y: 0, width: 0.1, height: 0.03), style: .android)])
}

@Test func touchMarksFollowAndFade() {
    var m = TouchMarks()
    m.down(id: 1, at: CGPoint(x: 10, y: 10), micros: 0)
    m.move(id: 1, to: CGPoint(x: 20, y: 30))
    #expect(m.marks(at: 50_000) == [.init(point: CGPoint(x: 20, y: 30), alpha: 1, scale: 1)])
    m.up(id: 1, at: nil, micros: 400_000)
    let fading = m.marks(at: 400_000 + 225_000)
    #expect(fading.count == 1 && abs(fading[0].alpha - 0.5) < 0.01 && fading[0].scale > 1)
    #expect(m.marks(at: 900_000).isEmpty)
    #expect(!m.isActive)
}

@Test func agentTapsShowBrieflyAndSwipesSlide() {
    var m = TouchMarks()
    m.tap(at: CGPoint(x: 5, y: 5), micros: 1_000)
    #expect(m.marks(at: 100_000).first?.alpha == 1) // held at least 150 ms
    m.swipe(from: CGPoint(x: 0, y: 100), to: CGPoint(x: 0, y: 0), micros: 1_000_000, durationMicros: 200_000)
    let mid = m.marks(at: 1_100_000)
    #expect(mid.count == 1 && abs(mid[0].point.y - 50) < 0.01)
}

@Test func demoRecorderWritesAFramedMovie() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mh-demo-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let writer = RecordingWriter(mode: .demo, folder: folder, base: "Demo", withAudio: false)
    let look = DemoDeviceLook(family: .iphone, screenPoints: CGSize(width: 200, height: 400), cornerRadius: 30, bezel: 8,
                              cutouts: [.init(rect: CGRect(x: 0.35, y: 0.02, width: 0.3, height: 0.04), style: .capsule)])
    // The recorder draws its first frame as soon as it starts, so the clock is read before it is made: every frame's
    // time is then at or after `start`.
    let start = MonoClock.nowMicros()
    let demo = try DemoRecorder(look: look, pixelsPerPoint: 2, dark: true, writer: writer, fps: 30)
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, 400, 800, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
    let picture = try #require(pb)
    for i in 0..<10 {
        demo.update(picture: picture, orientation: .up)
        if i == 3 { demo.touch { marks, now in marks.tap(at: CGPoint(x: 100, y: 200), micros: now) } }
        try await Task.sleep(for: .milliseconds(50))
    }
    demo.stop()
    let end = MonoClock.nowMicros()
    let result = await writer.finish(endMicros: end)
    #expect(result.error == nil)
    let url = try #require(result.files.first)
    #expect(url.pathExtension == "mp4")
    let p = try await probe(url)
    #expect(p.codec == kCMVideoCodecType_HEVC || p.codec == kCMVideoCodecType_H264)
    #expect(p.size == demo.canvas)
    #expect(p.frames >= 8)
    // The file runs from the first frame to the end, holding the last picture at least 1/60 s (RecordingWriter.close),
    // so it can be up to 1/60 s longer than the time between `start` and `end`. The movie keeps its length in 1/600 s.
    let span = Double(end - start) / 1_000_000
    #expect(span >= 0.5) // ten 50 ms sleeps
    #expect(result.duration > 0.3 && result.duration <= span + 1.0 / 60)
    #expect(abs(p.duration - result.duration) <= 1.0 / 600)
}
