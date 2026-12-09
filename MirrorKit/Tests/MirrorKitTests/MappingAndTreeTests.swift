import CoreGraphics
import CoreVideo
import Foundation
import Testing
@testable import MirrorKit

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

@Suite("UI tree trimming")
struct UITreeTests {
    let source: JSONValue = [
        "type": "XCUIElementTypeApplication", "name": "Settings", "label": "Settings", "rect": ["x": 0, "y": 0, "width": 1032, "height": 1376],
        "isVisible": "1", "isEnabled": "1",
        "children": [
            ["type": "Window", "rect": ["x": 0, "y": 0, "width": 1032, "height": 1376], "isVisible": "1", "children": [
                ["type": "Button", "label": "General", "name": "com.apple.settings.general", "rect": ["x": 10, "y": 100, "width": 300, "height": 44], "isVisible": "1", "isEnabled": "1"],
                ["type": "Other", "rect": ["x": 0, "y": 0, "width": 10, "height": 10], "isVisible": "1"],
                ["type": "StaticText", "label": "Hidden", "rect": ["x": 0, "y": 0, "width": 10, "height": 10], "isVisible": "0"],
                ["type": "Switch", "label": "Wi-Fi", "value": "1", "rect": ["x": 10, "y": 200, "width": 51, "height": 31], "isVisible": "1", "isEnabled": "0"],
            ]],
        ],
    ]

    @Test func keepsVisibleUsefulElements() {
        let els = UITreeTrimmer.elements(from: source)
        #expect(els.map(\.type) == ["Button", "Switch"])
        #expect(els[0].text == "General | com.apple.settings.general")
        #expect(els[0].centerX == 160 && els[0].centerY == 122)
        #expect(els[1].enabled == false)
    }

    @Test func renderIsCompactAndCapped() {
        let text = UITreeTrimmer.render(source)
        #expect(text.contains("Button \"General | com.apple.settings.general\" frame=(10,100,300,44) center=(160,122)"))
        #expect(text.contains("Switch \"Wi-Fi | 1\""))
        #expect(text.contains("disabled"))
        #expect(!text.contains("Hidden"))
        let capped = UITreeTrimmer.render(source, maxElements: 1)
        #expect(capped.contains("1 more elements not shown"))
        #expect(UITreeTrimmer.render(.object([:])).hasPrefix("No visible elements"))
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
