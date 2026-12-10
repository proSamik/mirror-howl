import CoreGraphics
import Foundation
import ImageIO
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
    /// in the same orientation as the picture.
    public static func recognize(image data: Data, screen: CGSizeValue) async throws -> [ScreenTextItem] {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw HubError("Could not read the screen picture.")
        }
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                func makeRequest(cpuOnly: Bool) -> VNRecognizeTextRequest {
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate
                    // UI labels are often not dictionary words ("Wi-Fi", "iCloud"): no correction.
                    request.usesLanguageCorrection = false
                    if cpuOnly, let cpu = MLComputeDevice.allComputeDevices.first(where: { if case .cpu = $0 { return true }; return false }),
                       let stages = try? request.supportedComputeStageDevices {
                        for stage in stages.keys { try? request.setComputeDevice(cpu, for: stage) }
                    }
                    return request
                }
                var request = makeRequest(cpuOnly: false)
                do {
                    do {
                        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                    } catch {
                        // The Neural Engine's compiled model can fail to load (seen after the disk filled up): the
                        // CPU reads the same text, a little slower.
                        request = makeRequest(cpuOnly: true)
                        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                    }
                    let items = (request.results ?? []).compactMap { o -> ScreenTextItem? in
                        guard let best = o.topCandidates(1).first, best.confidence >= 0.3 else { return nil }
                        let text = best.string.trimmingCharacters(in: .whitespacesAndNewlines)
                        return text.isEmpty ? nil : item(text: text, confidence: Double(best.confidence), box: o.boundingBox, screen: screen)
                    }
                    cont.resume(returning: readingOrder(items))
                } catch {
                    cont.resume(throwing: HubError("Text recognition failed: \(error.localizedDescription)"))
                }
            }
        }
    }
}
