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
/// reuses it for every request. Its accurate model runs on the Neural Engine from a compiled copy that the system
/// keeps per executable. When that copy goes away while the app runs (seen when the app was replaced on disk or the
/// system cleared its cache: every read then fails with `CRImageReaderError` and an E5RT "precompiled compute
/// operation" error), Vision keeps the broken reader, and asking for the CPU does not help: the reader still needs the
/// compiled model. A fresh process works, but it must compile the model again first, which takes 20 s to several
/// minutes (measured 22 s after a restart, 188 s for a new executable on a busy Mac).
///
/// So a failed read goes, in order, to: the app's reader on the Neural Engine, then on the CPU; a helper process (the
/// app itself, started with `helperArgument`) that gets `helperAnswerTimeout` to answer; and last Vision's fast
/// reader in the app, which needs no compiled model and answers in well under a second. A helper that does not answer
/// in time is left running in the background (never more than one) for up to `helperWarmUpLimit`, so its compile
/// finishes and the next helper starts warm; then it is killed. While the app's own reader keeps failing, reads skip
/// it for `cooldown`, then it is tried again.
public final class TextReader: @unchecked Sendable {
    /// `neuralEngine` and `cpu` are Vision's accurate reader; `fast` is its fast reader (no compiled model).
    public enum Engine: Sendable, Equatable { case neuralEngine, cpu, fast }

    /// The app's executable is started with this argument to read one picture (PNG on stdin, JSON lines on stdout).
    public static let helperArgument = "--mirror-howl-read-text"

    /// The Mac app's reader: Vision in this process, the helper when it is set (the app's executable).
    public static let shared = TextReader(
        local: { data, engine in try TextReader.visionRead(data, engine: engine) },
        helper: { data in
            #if os(macOS)
            guard let exe = TextReader.helperExecutable else { throw HubError("no text recognition helper is set") }
            return try TextHelper.shared.read(exe, image: data)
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
    /// The app's own accurate reader fails as a broken one does (a debug switch, `DMSimulateBrokenTextReader`, to
    /// check the recovery on a real device).
    public var simulateBrokenReader = false
    // Only touched on `queue`.
    private var localBrokenUntil: Date?
    /// How the last read was done (for logs and tests): "neuralEngine", "cpu", "helper" or "fast".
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
                    if localBrokenUntil != nil { Self.log.info("text recognition in the app works again") }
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
            Self.log.error("text recognition helper: \(error.localizedDescription, privacy: .public); reading with the fast reader")
            if failure == nil { failure = error }
        }
        do {
            let lines = try local(data, .fast)
            lastPath = "fast"
            return lines
        } catch let e as HubError where e == TextReader.unreadable {
            throw e
        } catch {
            let reason = (failure ?? error).localizedDescription
            throw HubError("Text recognition failed: \(reason)")
        }
    }

    static let log = Logger(subsystem: "MirrorHowl", category: "text")
    static let unreadable = HubError("Could not read the screen picture.")

    /// Vision in this process. `.cpu` asks for every stage on the CPU (a reader of its own); `.fast` uses Vision's
    /// fast reader, which needs no compiled Neural Engine model.
    public static func visionRead(_ data: Data, engine: Engine) throws -> [RecognizedLine] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw unreadable }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = engine == .fast ? .fast : .accurate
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
    /// One helper run, killed after `timeout` seconds (see `TextHelper` for the one that warms up in the background).
    public static func runHelper(_ executable: URL, image: Data, timeout: TimeInterval = 20) throws -> [RecognizedLine] {
        try TextHelper(answerTimeout: timeout, warmUpLimit: 0).read(executable, image: image)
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

#if os(macOS)
/// Starts the text recognition helper (`executable --mirror-howl-read-text`) for one picture and reads its answer:
/// JSON `[RecognizedLine]`, or `{"error": "..."}` with a non-zero exit.
///
/// A fresh process may first have to compile Vision's model, which takes far longer than a caller should wait. A
/// helper that has not answered in `answerTimeout` is therefore not killed at once: it keeps running in the background
/// until `warmUpLimit` (its answer is dropped), so the compiled model is saved and the next helper is quick. Only one
/// runs at a time: while one warms up, `read` fails at once (the caller then uses the fast reader). A helper still
/// running at `warmUpLimit` is stuck: it is terminated, then killed, and the next read starts a new one. The
/// executable is looked up again for every helper, so an app replaced on disk starts its new executable.
public final class TextHelper: @unchecked Sendable {
    public static let shared = TextHelper()

    public let answerTimeout: TimeInterval
    public let warmUpLimit: TimeInterval
    private let lock = NSLock()
    private var warming: Process?

    public init(answerTimeout: TimeInterval = 10, warmUpLimit: TimeInterval = 300) {
        self.answerTimeout = answerTimeout
        self.warmUpLimit = warmUpLimit
    }

    /// Whether a helper that did not answer in time is still running in the background.
    public var isWarming: Bool { lock.withLock { warming?.isRunning ?? false } }

    public func read(_ executable: URL, image: Data) throws -> [RecognizedLine] {
        try lock.withLock {
            if let w = warming, w.isRunning {
                throw HubError("the text recognition helper is still preparing its model")
            }
            warming = nil
        }
        let process = Process()
        process.executableURL = executable.resolvingSymlinksInPath()
        process.arguments = [TextReader.helperArgument]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        // Read while writing: a large answer must not block the helper on a full pipe. The read also goes on after a
        // timeout, so a helper left warming up never blocks on its output.
        nonisolated(unsafe) var answer = Data()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue(label: "mirrorhowl.text-helper.read").async {
            answer = output.fileHandleForReading.readDataToEndOfFile()
            readDone.signal()
        }
        DispatchQueue(label: "mirrorhowl.text-helper.write").async {
            try? input.fileHandleForWriting.write(contentsOf: image)
            try? input.fileHandleForWriting.close()
        }
        if done.wait(timeout: .now() + answerTimeout) == .timedOut {
            if warmUpLimit > 0 {
                lock.withLock { warming = process }
                DispatchQueue.global().asyncAfter(deadline: .now() + max(warmUpLimit - answerTimeout, 0)) { [weak self] in
                    guard process.isRunning else { return }
                    TextReader.log.error("text recognition helper still running after \(Int(self?.warmUpLimit ?? 0)) s: stopping it")
                    Self.stop(process)
                }
                throw HubError("the text recognition helper did not answer in \(Int(answerTimeout)) s (it keeps preparing in the background)")
            }
            Self.stop(process)
            _ = readDone.wait(timeout: .now() + 2)
            throw HubError("the text recognition helper did not answer in \(Int(answerTimeout)) s")
        }
        _ = readDone.wait(timeout: .now() + 2)
        return try TextReader.decodeHelperAnswer(answer, status: process.terminationStatus)
    }

    /// SIGTERM, then SIGKILL when it is still there a second later (a helper stuck in a system call).
    static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            if process.isRunning { kill(pid, SIGKILL) }
        }
    }
}
#endif
