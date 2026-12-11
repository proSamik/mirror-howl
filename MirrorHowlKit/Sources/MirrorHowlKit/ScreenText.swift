import CoreGraphics
import Foundation
import ImageIO
import os
import CoreML
import Vision

/// A line of text read from the screen, with its frame in device points (origin top left, current orientation).
public struct ScreenTextItem: Sendable, Equatable {
    public var text: String
    public var x: Double, y: Double, width: Double, height: Double
    public var confidence: Double
    public var centerX: Double { x + width / 2 }
    public var centerY: Double { y + height / 2 }

    public init(text: String, x: Double, y: Double, width: Double, height: Double, confidence: Double = 1) {
        self.text = text; self.x = x; self.y = y; self.width = width; self.height = height; self.confidence = confidence
    }
}

/// What is written on the screen, read with Vision's text recognition from the newest screen picture. It replaces an
/// accessibility tree: no helper runs on the device, but icons and images without text are not seen.
public enum ScreenText {
    /// A Vision box (0...1, origin bottom left) on an upright picture to device points.
    public static func item(text: String, confidence: Double, box: CGRect, screen: CGSizeValue) -> ScreenTextItem {
        ScreenTextItem(text: text, x: box.minX * screen.width, y: (1 - box.maxY) * screen.height,
                       width: box.width * screen.width, height: box.height * screen.height, confidence: confidence)
    }

    /// The list agents read, in reading order. `maxElements` keeps responses small.
    public static func render(_ items: [ScreenTextItem], maxElements: Int = 400) -> String {
        guard !items.isEmpty else { return "No text found on the screen. Take a screenshot to see it, and tap by position." }
        var lines = ["\(items.count) text items on screen (read with text recognition). Format: \"text\" frame=(x,y,w,h) center=(x,y), in device points. Icons and pictures without text are not listed: take a screenshot for those."]
        for e in items.prefix(maxElements) {
            lines.append("\"\(e.text)\" frame=(\(fmt(e.x)),\(fmt(e.y)),\(fmt(e.width)),\(fmt(e.height))) center=(\(fmt(e.centerX)),\(fmt(e.centerY)))")
        }
        if items.count > maxElements { lines.append("... \(items.count - maxElements) more not shown.") }
        return lines.joined(separator: "\n")
    }

    /// Top to bottom, then left to right (items on one row share a row when their centres are within half a line).
    public static func readingOrder(_ items: [ScreenTextItem]) -> [ScreenTextItem] {
        items.sorted { a, b in
            let row = max(min(a.height, b.height) / 2, 1)
            if abs(a.centerY - b.centerY) > row { return a.centerY < b.centerY }
            return a.x < b.x
        }
    }

    /// Lower case, single spaces, without the chevrons and punctuation that read around labels ("General >").
    static func normalized(_ s: String) -> String {
        let trimmed = s.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":>›‹<.,")))
        return trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Items showing `label`, best first: the whole text, then the label as whole words in a longer line, then
    /// anywhere in a line. For a longer line the frame is narrowed to the matching part (by character position).
    public static func find(_ label: String, in items: [ScreenTextItem]) -> [ScreenTextItem] {
        let wanted = normalized(label)
        guard !wanted.isEmpty else { return [] }
        var ranked: [(rank: Int, order: Int, item: ScreenTextItem)] = []
        for (order, item) in readingOrder(items).enumerated() {
            let text = normalized(item.text)
            if text == wanted { ranked.append((0, order, item)); continue }
            guard let range = text.range(of: wanted) else { continue }
            let before = range.lowerBound == text.startIndex ? " " : text[text.index(before: range.lowerBound)]
            let after = range.upperBound == text.endIndex ? " " : text[range.upperBound]
            let wholeWords = !before.isLetter && !before.isNumber && !after.isLetter && !after.isNumber
            ranked.append((wholeWords ? 1 : 2, order, narrowed(item, to: range, in: text)))
        }
        return ranked.sorted { ($0.rank, $0.order) < ($1.rank, $1.order) }.map(\.item)
    }

    /// The part of a line's frame that holds `range`, assuming characters of equal width.
    static func narrowed(_ item: ScreenTextItem, to range: Range<String.Index>, in text: String) -> ScreenTextItem {
        let count = Double(max(text.count, 1))
        let start = Double(text.distance(from: text.startIndex, to: range.lowerBound)) / count
        let length = Double(text.distance(from: range.lowerBound, to: range.upperBound)) / count
        var n = item
        n.x = item.x + item.width * start
        n.width = item.width * length
        return n
    }

    private static func fmt(_ v: Double) -> String { v.rounded() == v ? String(Int(v)) : String(format: "%.1f", v) }

    /// Reads the text on an upright screen picture (PNG or any image format). `screen` is the screen size in points
    /// in the same orientation as the picture. Never two at once, and it recovers by itself when Vision's text
    /// reader breaks (see `TextReader`).
    public static func recognize(image data: Data, screen: CGSizeValue) async throws -> [ScreenTextItem] {
        let lines = try await TextReader.shared.read(data)
        return readingOrder(lines.compactMap { line in
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.confidence >= 0.3, !text.isEmpty else { return nil }
            return item(text: text, confidence: line.confidence,
                        box: CGRect(x: line.x, y: line.y, width: line.width, height: line.height), screen: screen)
        })
    }
}

/// A line Vision read: its text, confidence and box (0...1, origin bottom left). Codable: the helper process sends
/// these back as JSON.
public struct RecognizedLine: Codable, Sendable, Equatable {
    public var text: String
    public var confidence: Double
    public var x: Double, y: Double, width: Double, height: Double

    public init(text: String, confidence: Double, x: Double, y: Double, width: Double, height: Double) {
        self.text = text; self.confidence = confidence; self.x = x; self.y = y; self.width = width; self.height = height
    }
}

/// Runs Vision's text recognition, one picture at a time, and recovers when it breaks.
///
/// Vision keeps one text reader (CoreRecognition's CRImageReader) per configuration for the life of the process and
/// reuses it for every request. When that reader fails in a way Vision does not expect (seen after the Mac app ran for
/// a long time: every call then fails with a CRImageReaderError until the app restarts), Vision keeps the broken
/// reader, so a new request object does not help. Here a failed read is tried again on the CPU (a reader of its own),
/// then in a short-lived helper process (the app itself, started with `helperArgument`), which always starts with a
/// fresh reader. While the app's own readers keep failing, reads go to the helper for `cooldown`, then the app's own
/// reader is tried again.
public final class TextReader: @unchecked Sendable {
    public enum Engine: Sendable, Equatable { case neuralEngine, cpu }

    /// The app's executable is started with this argument to read one picture (PNG on stdin, JSON lines on stdout).
    public static let helperArgument = "--mirror-howl-read-text"

    /// The Mac app's reader: Vision in this process, the helper when it is set (the app's executable).
    public static let shared = TextReader(
        local: { data, engine in try TextReader.visionRead(data, engine: engine) },
        helper: { data in
            #if os(macOS)
            guard let exe = TextReader.helperExecutable else { throw HubError("Text recognition failed and no helper is set.") }
            return try TextReader.runHelper(exe, image: data)
            #else
            throw HubError("Text recognition failed.")
            #endif
        })

    /// The executable started for a fresh reader. The Mac app sets it to its own executable at launch.
    nonisolated(unsafe) public static var helperExecutable: URL?

    private let local: @Sendable (Data, Engine) throws -> [RecognizedLine]
    private let helper: @Sendable (Data) throws -> [RecognizedLine]
    private let queue = DispatchQueue(label: "mirrorhowl.text-reader")
    private let now: @Sendable () -> Date
    public var cooldown: TimeInterval = 300
    /// The app's own reader fails as a broken one does (a debug switch, to check the recovery on a real device).
    public var simulateBrokenReader = false
    // Only touched on `queue`.
    private var localBrokenUntil: Date?
    /// How the last read was done (for logs and tests): "neuralEngine", "cpu" or "helper".
    public private(set) var lastPath = ""

    public init(local: @escaping @Sendable (Data, Engine) throws -> [RecognizedLine],
                helper: @escaping @Sendable (Data) throws -> [RecognizedLine],
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.local = local
        self.helper = helper
        self.now = now
    }

    public func read(_ data: Data) async throws -> [RecognizedLine] {
        try await withCheckedThrowingContinuation { cont in
            queue.async { cont.resume(with: Result { try self.readNow(data) }) }
        }
    }

    /// One read, on `queue`.
    func readNow(_ data: Data) throws -> [RecognizedLine] {
        var failure: Error?
        if localBrokenUntil.map({ now() >= $0 }) ?? true {
            for engine in [Engine.neuralEngine, .cpu] {
                do {
                    if simulateBrokenReader {
                        throw NSError(domain: "CRImageReaderErrorDomain", code: -1, userInfo: [NSLocalizedDescriptionKey: "CRImageReaderError (simulated)"])
                    }
                    let lines = try local(data, engine)
                    localBrokenUntil = nil
                    lastPath = "\(engine)"
                    return lines
                } catch let e as HubError where e == TextReader.unreadable {
                    throw e // the picture, not the reader
                } catch {
                    failure = error
                }
            }
            localBrokenUntil = now().addingTimeInterval(cooldown)
            Self.log.error("text recognition failed in the app (\((failure?.localizedDescription ?? ""), privacy: .public)); using a fresh helper process for \(Int(self.cooldown)) s")
        }
        do {
            let lines = try helper(data)
            lastPath = "helper"
            Self.log.info("text read by the helper process (\(lines.count) lines)")
            return lines
        } catch {
            let reason = (failure ?? error).localizedDescription
            throw HubError("Text recognition failed: \(reason)")
        }
    }

    static let log = Logger(subsystem: "MirrorHowl", category: "text")
    static let unreadable = HubError("Could not read the screen picture.")

    /// Vision in this process. `.cpu` runs every stage on the CPU, which gives the request a reader of its own (the
    /// Neural Engine's compiled model can also fail to load, seen after the disk filled up).
    public static func visionRead(_ data: Data, engine: Engine) throws -> [RecognizedLine] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw unreadable }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // UI labels are often not dictionary words ("Wi-Fi", "iCloud"): no correction.
        request.usesLanguageCorrection = false
        if engine == .cpu, let cpu = MLComputeDevice.allComputeDevices.first(where: { if case .cpu = $0 { return true }; return false }),
           let stages = try? request.supportedComputeStageDevices {
            for stage in stages.keys { try? request.setComputeDevice(cpu, for: stage) }
        }
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { o in
            guard let best = o.topCandidates(1).first else { return nil }
            let b = o.boundingBox
            return RecognizedLine(text: best.string, confidence: Double(best.confidence), x: b.minX, y: b.minY, width: b.width, height: b.height)
        }
    }

    #if os(macOS)
    /// Starts `executable helperArgument`, writes the picture to it and reads its answer: JSON `[RecognizedLine]`, or
    /// `{"error": "..."}` with a non-zero exit. Killed after `timeout` seconds.
    public static func runHelper(_ executable: URL, image: Data, timeout: TimeInterval = 20) throws -> [RecognizedLine] {
        let process = Process()
        process.executableURL = executable
        process.arguments = [helperArgument]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        // Read while writing: a large answer must not block the helper on a full pipe.
        let reader = DispatchQueue(label: "mirrorhowl.text-helper.read")
        nonisolated(unsafe) var answer = Data()
        let readDone = DispatchSemaphore(value: 0)
        reader.async { answer = output.fileHandleForReading.readDataToEndOfFile(); readDone.signal() }
        try? input.fileHandleForWriting.write(contentsOf: image)
        try? input.fileHandleForWriting.close()
        if done.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = readDone.wait(timeout: .now() + 2)
            throw HubError("the text recognition helper did not answer in \(Int(timeout)) s")
        }
        _ = readDone.wait(timeout: .now() + 2)
        return try decodeHelperAnswer(answer, status: process.terminationStatus)
    }

    static func decodeHelperAnswer(_ data: Data, status: Int32) throws -> [RecognizedLine] {
        if status == 0, let lines = try? JSONDecoder().decode([RecognizedLine].self, from: data) { return lines }
        struct Failure: Decodable { let error: String }
        let message = (try? JSONDecoder().decode(Failure.self, from: data))?.error ?? "the text recognition helper stopped (status \(status))"
        throw HubError(message)
    }

    /// The helper's side: when the process was started with `helperArgument`, reads one picture from stdin, writes the
    /// lines as JSON to stdout and exits. Call it first thing at launch; it returns only when not asked.
    public static func runAsHelperIfAsked(arguments: [String] = CommandLine.arguments) {
        guard arguments.dropFirst().first == helperArgument else { return }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        let out = FileHandle.standardOutput
        do {
            let lines: [RecognizedLine]
            do { lines = try visionRead(data, engine: .neuralEngine) } catch let e as HubError where e == unreadable { throw e }
            catch { lines = try visionRead(data, engine: .cpu) }
            try out.write(contentsOf: JSONEncoder().encode(lines))
            exit(0)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            try? out.write(contentsOf: JSONEncoder().encode(["error": message]))
            exit(1)
        }
    }
    #endif
}
