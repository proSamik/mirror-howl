import CoreGraphics
import CoreVideo
import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Coordinate mapping")
struct CoordinateMapperTests {
    // Portrait iPad 1032x1376 pt shown in a wide 1000x500 view: letterboxed left and right.
    let mapper = CoordinateMapper(viewSize: CGSize(width: 1000, height: 500), contentSize: CGSize(width: 1032, height: 1376),
                                  deviceSize: CGSize(width: 1032, height: 1376))

    @Test func contentRectIsCenteredAspectFit() {
        let r = mapper.contentRect
        #expect(abs(r.height - 500) < 0.001)
        #expect(abs(r.width - 375) < 0.001)
        #expect(abs(r.minX - 312.5) < 0.001 && r.minY == 0)
    }

    @Test func mapsCornersAndCentre() throws {
        let r = mapper.contentRect
        let tl = try #require(mapper.devicePoint(fromView: CGPoint(x: r.minX, y: r.minY)))
        #expect(tl == .zero)
        let c = try #require(mapper.devicePoint(fromView: CGPoint(x: r.midX, y: r.midY)))
        #expect(abs(c.x - 516) < 0.001 && abs(c.y - 688) < 0.001)
        let br = try #require(mapper.devicePoint(fromView: CGPoint(x: r.maxX, y: r.maxY)))
        #expect(abs(br.x - 1032) < 0.001 && abs(br.y - 1376) < 0.001)
    }

    @Test func pointsOnLetterboxBarsAreNil() {
        #expect(mapper.devicePoint(fromView: CGPoint(x: 10, y: 250)) == nil)
        #expect(mapper.devicePoint(fromView: CGPoint(x: 990, y: 250)) == nil)
        let clamped = mapper.clampedDevicePoint(fromView: CGPoint(x: 10, y: 250))
        #expect(clamped.x == 0 && abs(clamped.y - 688) < 0.001)
    }

    @Test func roundTripsThroughView() throws {
        let p = CGPoint(x: 100, y: 1200)
        let v = mapper.viewPoint(fromDevice: p)
        let back = try #require(mapper.devicePoint(fromView: v))
        #expect(abs(back.x - p.x) < 0.001 && abs(back.y - p.y) < 0.001)
    }

    @Test func landscapeSizes() {
        let raw = CGSize(width: 1080, height: 1440) // encoded portrait buffer
        #expect(CoordinateMapper.uprightSize(raw: raw, orientation: .left) == CGSize(width: 1440, height: 1080))
        #expect(CoordinateMapper.uprightSize(raw: raw, orientation: .down) == raw)
        #expect(CoordinateMapper.orientedDeviceSize(portraitPoints: CGSize(width: 820, height: 1180), orientation: .right) == CGSize(width: 1180, height: 820))
    }

    @Test func pixelContentAndPointDeviceSizesMix() throws {
        // Content in pixels (2x), device in points: same aspect, mapping still in points.
        let m = CoordinateMapper(viewSize: CGSize(width: 410, height: 590), contentSize: CGSize(width: 1640, height: 2360),
                                 deviceSize: CGSize(width: 820, height: 1180))
        let p = try #require(m.devicePoint(fromView: CGPoint(x: 205, y: 295)))
        #expect(abs(p.x - 410) < 0.001 && abs(p.y - 590) < 0.001)
    }
}

@Suite("Screen text")
struct ScreenTextTests {
    let screen = CGSizeValue(width: 1000, height: 500)

    @Test func visionBoxesBecomePointsFromTheTop() {
        // Vision's origin is the bottom left: a box at the top left corner.
        let e = ScreenText.item(text: "General", confidence: 1, box: CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.1), screen: screen)
        #expect(abs(e.x - 100) < 1e-9 && abs(e.y - 50) < 1e-9 && abs(e.width - 200) < 1e-9 && abs(e.height - 50) < 1e-9)
        #expect(abs(e.centerX - 200) < 1e-9 && abs(e.centerY - 75) < 1e-9)
    }

    @Test func matchesWholeTextThenWordsThenAnywhere() {
        let items = [
            ScreenTextItem(text: "General Info", x: 0, y: 100, width: 120, height: 20),
            ScreenTextItem(text: "Generally", x: 0, y: 200, width: 90, height: 20),
            ScreenTextItem(text: "General >", x: 0, y: 300, width: 90, height: 20),
        ]
        #expect(ScreenText.find("general", in: items).map(\.text) == ["General >", "General Info", "Generally"])
        // A word inside a longer line is narrowed to that word.
        let info = ScreenText.find("Info", in: items)[0]
        #expect(abs(info.x - 80) < 1e-9 && abs(info.width - 40) < 1e-9)
        #expect(ScreenText.find("Bluetooth", in: items).isEmpty)
        #expect(ScreenText.find("  ", in: items).isEmpty)
    }

    @Test func readingOrderKeepsRowsTogether() {
        let items = [
            ScreenTextItem(text: "right", x: 500, y: 102, width: 50, height: 20),
            ScreenTextItem(text: "below", x: 0, y: 200, width: 50, height: 20),
            ScreenTextItem(text: "left", x: 10, y: 100, width: 50, height: 20),
        ]
        #expect(ScreenText.readingOrder(items).map(\.text) == ["left", "right", "below"])
    }

    @Test func renderIsCompactAndCapped() {
        let items = [ScreenTextItem(text: "General", x: 10, y: 100, width: 300, height: 44), ScreenTextItem(text: "Wi-Fi", x: 10, y: 200, width: 51, height: 31)]
        let text = ScreenText.render(items)
        #expect(text.contains("\"General\" frame=(10,100,300,44) center=(160,122)"))
        #expect(ScreenText.render(items, maxElements: 1).contains("1 more not shown"))
        #expect(ScreenText.render([]).hasPrefix("No text found"))
    }

    @Test func recognizesDrawnText() async throws {
        let png = TextPicture.png(width: 800, height: 400, lines: [("Bluetooth", 100, 100, 48), ("Airplane Mode", 100, 250, 48)])
        let items = try await ScreenText.recognize(image: png, screen: CGSizeValue(width: 400, height: 200))
        let bt = try #require(ScreenText.find("Bluetooth", in: items).first)
        // Drawn from (100, 100) px, 48 px tall: about (50, 50) pt with a 24 pt line.
        #expect(abs(bt.x - 50) < 6 && abs(bt.centerY - 62) < 8)
        #expect(ScreenText.find("Airplane Mode", in: items).count == 1)
        await #expect(throws: HubError.self) { try await ScreenText.recognize(image: Data([1, 2, 3]), screen: screen) }
    }
}

@Suite("HTTP parsing")
struct HTTPParserTests {
    @Test func parsesCompleteRequest() throws {
        let raw = Data("POST /mcp?x=1&y=two HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer abc\r\nContent-Length: 4\r\n\r\nbody".utf8)
        guard case .complete(let r) = HTTPRequestParser.parse(raw) else { Issue.record("expected complete"); return }
        #expect(r.method == "POST" && r.path == "/mcp")
        #expect(r.query == ["x": "1", "y": "two"])
        #expect(r.headers["authorization"] == "Bearer abc")
        #expect(r.body == Data("body".utf8))
    }

    @Test func waitsForBody() {
        let raw = Data("POST /mcp HTTP/1.1\r\nContent-Length: 10\r\n\r\nshort".utf8)
        guard case .incomplete = HTTPRequestParser.parse(raw) else { Issue.record("expected incomplete"); return }
        guard case .incomplete = HTTPRequestParser.parse(Data("GET / HTTP/1.1\r\n".utf8)) else { Issue.record("expected incomplete"); return }
    }

    @Test func rejectsHugeBodies() {
        let raw = Data("POST /mcp HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n".utf8)
        guard case .tooLarge = HTTPRequestParser.parse(raw) else { Issue.record("expected tooLarge"); return }
    }

    @Test func serializesResponse() {
        let text = String(decoding: HTTPResponse.json(["ok": true]).serialized(), as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(text.contains("Content-Type: application/json\r\n"))
        #expect(text.hasSuffix("\r\n\r\n{\"ok\":true}"))
    }
}

@Suite("Frame images")
struct FrameImageTests {
    func makeBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:]]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        let buffer = try #require(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 0x80, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    @Test func pngIsUprightAndScaled() throws {
        let encoder = FrameImageEncoder()
        let buffer = try makeBuffer(width: 400, height: 300)
        let up = try #require(encoder.encode(buffer, orientation: .up, maxWidth: nil, format: .png))
        #expect(FrameImageEncoder.pixelSize(of: up)! == (400, 300))
        let rotated = try #require(encoder.encode(buffer, orientation: .right, maxWidth: nil, format: .png))
        #expect(FrameImageEncoder.pixelSize(of: rotated)! == (300, 400))
        let small = try #require(encoder.encode(buffer, orientation: .up, maxWidth: 200, format: .jpeg(quality: 0.7)))
        #expect(FrameImageEncoder.pixelSize(of: small)! == (200, 150))
        #expect(Array(up.prefix(4)) == [0x89, 0x50, 0x4E, 0x47])
        #expect(Array(small.prefix(2)) == [0xFF, 0xD8])
    }
}
