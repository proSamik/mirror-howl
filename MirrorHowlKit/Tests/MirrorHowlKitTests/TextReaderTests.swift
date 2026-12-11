import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MirrorHowlKit

/// Counts calls and fails the way a broken Vision reader does, until told otherwise.
final class FakeReaders: @unchecked Sendable {
    private let lock = NSLock()
    private var _localFails: Set<TextReader.Engine> = [.neuralEngine, .cpu]
    private var _helperFails = false
    private var _calls: [String] = []
    var localFails: Set<TextReader.Engine> { get { lock.withLock { _localFails } } set { lock.withLock { _localFails = newValue } } }
    var helperFails: Bool { get { lock.withLock { _helperFails } } set { lock.withLock { _helperFails = newValue } } }
    var calls: [String] { lock.withLock { _calls } }
    func reset() { lock.withLock { _calls = [] } }

    static let line = RecognizedLine(text: "Start Sharing", confidence: 1, x: 0.1, y: 0.1, width: 0.3, height: 0.05)
    static let readerError = NSError(domain: "CRImageReaderErrorDomain", code: -1,
                                     userInfo: [NSLocalizedDescriptionKey: "CRImageReaderError"])

    func local(_ data: Data, _ engine: TextReader.Engine) throws -> [RecognizedLine] {
        let fails = lock.withLock { _calls.append("\(engine)"); return _localFails.contains(engine) }
        if fails { throw Self.readerError }
        return [Self.line]
    }

    func helper(_ data: Data) throws -> [RecognizedLine] {
        let fails = lock.withLock { _calls.append("helper"); return _helperFails }
        if fails { throw HubError("helper failed") }
        return [Self.line]
    }
}

final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = Date(timeIntervalSince1970: 0)
    var now: Date { lock.withLock { t } }
    func advance(_ s: TimeInterval) { lock.withLock { t += s } }
}

@Suite("Text reader recovery")
struct TextReaderTests {
    func reader(_ fake: FakeReaders, _ clock: FakeClock) -> TextReader {
        TextReader(local: { try fake.local($0, $1) }, helper: { try fake.helper($0) }, now: { clock.now })
    }

    @Test func aWorkingReaderStaysInTheApp() async throws {
        let fake = FakeReaders(), clock = FakeClock()
        fake.localFails = []
        let r = reader(fake, clock)
        #expect(try await r.read(Data()) == [FakeReaders.line])
        #expect(fake.calls == ["neuralEngine"])
        #expect(r.lastPath == "neuralEngine")
    }

    @Test func aBrokenNeuralEngineReaderIsRetriedOnTheCPU() async throws {
        let fake = FakeReaders(), clock = FakeClock()
        fake.localFails = [.neuralEngine]
        let r = reader(fake, clock)
        #expect(try await r.read(Data()).count == 1)
        #expect(fake.calls == ["neuralEngine", "cpu"])
    }

    /// The bug: every read failed with CRImageReaderError until the app restarted. Now the read that hits it is
    /// answered by a fresh helper, later reads skip the broken reader, and the app's reader is tried again later.
    @Test func aBrokenReaderRecoversThroughTheHelperAndIsTriedAgainLater() async throws {
        let fake = FakeReaders(), clock = FakeClock()
        let r = reader(fake, clock)
        #expect(try await r.read(Data()) == [FakeReaders.line])
        #expect(fake.calls == ["neuralEngine", "cpu", "helper"])
        #expect(r.lastPath == "helper")

        fake.reset()
        clock.advance(10)
        #expect(try await r.read(Data()).count == 1)
        #expect(fake.calls == ["helper"])

        // After the cooldown, the app's own reader works again (as after a restart): it is used.
        fake.reset()
        fake.localFails = []
        clock.advance(r.cooldown)
        #expect(try await r.read(Data()).count == 1)
        #expect(fake.calls == ["neuralEngine"])
    }

    @Test func whenEverythingFailsTheErrorNamesTheReadersError() async {
        let fake = FakeReaders(), clock = FakeClock()
        fake.helperFails = true
        let r = reader(fake, clock)
        await #expect(throws: HubError("Text recognition failed: CRImageReaderError")) { try await r.read(Data()) }
    }

    @Test func anUnreadablePictureIsNotTakenForABrokenReader() async {
        let clock = FakeClock()
        let r = TextReader(local: { data, engine in try TextReader.visionRead(data, engine: engine) },
                           helper: { _ in Issue.record("the helper must not run for a bad picture"); return [] },
                           now: { clock.now })
        await #expect(throws: TextReader.unreadable) { try await r.read(Data("not a picture".utf8)) }
    }

    @Test func readsAreNeverRunAtOnce() async throws {
        let inside = FakeCounter()
        let r = TextReader(local: { _, _ in
            inside.enter(); defer { inside.leave() }
            Thread.sleep(forTimeInterval: 0.01)
            return []
        }, helper: { _ in [] })
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { _ = try await r.read(Data()) } }
            try await group.waitForAll()
        }
        #expect(inside.most == 1)
    }

    // MARK: The helper process

    func script(_ body: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("text-helper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("helper.sh")
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @Test func theHelpersAnswerIsDecoded() throws {
        let exe = try script("""
        [ "$1" = "\(TextReader.helperArgument)" ] || exit 3
        cat > /dev/null
        printf '[{"text":"OK","confidence":0.9,"x":0.1,"y":0.2,"width":0.3,"height":0.04}]'
        """)
        defer { try? FileManager.default.removeItem(at: exe.deletingLastPathComponent()) }
        let lines = try TextReader.runHelper(exe, image: Data(repeating: 7, count: 300_000))
        #expect(lines == [RecognizedLine(text: "OK", confidence: 0.9, x: 0.1, y: 0.2, width: 0.3, height: 0.04)])
    }

    @Test func theHelpersErrorIsPassedOn() throws {
        let exe = try script(#"cat > /dev/null; printf '{"error":"no reader"}'; exit 1"#)
        defer { try? FileManager.default.removeItem(at: exe.deletingLastPathComponent()) }
        #expect(throws: HubError("no reader")) { try TextReader.runHelper(exe, image: Data()) }
    }

    @Test func aHelperThatHangsIsStopped() throws {
        let exe = try script("sleep 30")
        defer { try? FileManager.default.removeItem(at: exe.deletingLastPathComponent()) }
        let start = Date()
        #expect(throws: HubError.self) { try TextReader.runHelper(exe, image: Data(), timeout: 1) }
        #expect(Date().timeIntervalSince(start) < 10)
    }

    // MARK: Vision itself

    @Test func visionReadsTextFromAPicture() throws {
        let png = try Self.picture(of: "Start Sharing")
        let lines = try TextReader.visionRead(png, engine: .neuralEngine)
        #expect(lines.contains { $0.text.contains("Start Sharing") })
        let cpu = try TextReader.visionRead(png, engine: .cpu)
        #expect(cpu.contains { $0.text.contains("Start Sharing") })
    }

    static func picture(of text: String) throws -> Data {
        let w = 600, h = 200
        let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let font = CTFontCreateWithName("Helvetica" as CFString, 48, nil)
        let attributed = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
        ])
        ctx.textPosition = CGPoint(x: 40, y: 80)
        CTLineDraw(CTLineCreateWithAttributedString(attributed), ctx)
        let image = try #require(ctx.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return data as Data
    }
}

final class FakeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var now = 0
    private(set) var most = 0
    func enter() { lock.withLock { now += 1; most = max(most, now) } }
    func leave() { lock.withLock { now -= 1 } }
}
