import CoreGraphics
import CoreVideo
import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Mac camera extension logic")
struct VirtualCameraTests {
    @Test func formatChoice() {
        #expect(VirtualCamera.outputSize(input: CGSize(width: 1280, height: 720), allow1080: true) == VirtualCamera.standardSize)
        #expect(VirtualCamera.outputSize(input: CGSize(width: 1920, height: 1080), allow1080: false) == VirtualCamera.standardSize)
        #expect(VirtualCamera.outputSize(input: CGSize(width: 1920, height: 1080), allow1080: true) == VirtualCamera.fullHDSize)
        #expect(VirtualCamera.outputSize(input: CGSize(width: 1080, height: 1920), allow1080: true) == VirtualCamera.fullHDSize)
    }

    @Test func letterbox() {
        // A portrait phone picture gets side bars.
        let r = VirtualCamera.letterboxRect(input: CGSize(width: 720, height: 1280), output: CGSize(width: 1280, height: 720))
        #expect(r.height == 720 && r.width == 405 && r.minX == 438 && r.minY == 0)
        #expect(VirtualCamera.letterboxRect(input: CGSize(width: 1920, height: 1080), output: CGSize(width: 1280, height: 720)) == CGRect(x: 0, y: 0, width: 1280, height: 720))
        #expect(VirtualCamera.letterboxRect(input: .zero, output: CGSize(width: 1, height: 1)) == .zero)
    }

    @Test func mirroring() {
        #expect(!VirtualCamera.shouldMirror(.webcam, position: .front))
        #expect(!VirtualCamera.shouldMirror(.webcam, position: .back))
        #expect(VirtualCamera.shouldMirror(.macPreview, position: .front))
        #expect(!VirtualCamera.shouldMirror(.macPreview, position: .back))
    }

    @Test func cameraDemand() {
        #expect(VirtualCamera.demand(inUse: true, cameraOn: false, startedByMac: false, idleFor: 0) == .start)
        #expect(VirtualCamera.demand(inUse: true, cameraOn: true, startedByMac: true, idleFor: 0) == .keep)
        #expect(VirtualCamera.demand(inUse: false, cameraOn: true, startedByMac: true, idleFor: 5) == .keep)
        #expect(VirtualCamera.demand(inUse: false, cameraOn: true, startedByMac: true, idleFor: 10) == .stop)
        // The user turned it on themselves: the Mac never turns it off.
        #expect(VirtualCamera.demand(inUse: false, cameraOn: true, startedByMac: false, idleFor: 60) == .keep)
        #expect(VirtualCamera.inUseProperty == "4cc_dmus_glob_0000")
    }

    @Test func placeholderIsDarkWithText() throws {
        let pb = try #require(PlaceholderFrame.render(width: 1280, height: 720))
        #expect(CVPixelBufferGetWidth(pb) == 1280 && CVPixelBufferGetHeight(pb) == 720)
        #expect(CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA)
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(pb)
        var sum = 0, bright = 0, count = 0
        for y in stride(from: 0, to: 720, by: 4) {
            for x in stride(from: 0, to: 1280, by: 4) {
                let p = base + y * row + x * 4
                let luma = (Int(p[0]) + Int(p[1]) + Int(p[2])) / 3
                sum += luma; count += 1
                if luma > 150 { bright += 1 }
            }
        }
        #expect(sum / count < 50) // dark overall
        #expect(bright > 50) // but the text and glyph are drawn
        // The corners stay dark.
        #expect(base[0] < 40 && base[1] < 40 && base[2] < 40)
    }
}
