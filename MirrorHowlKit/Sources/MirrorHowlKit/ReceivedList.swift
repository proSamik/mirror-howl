import Foundation

/// One row of the Mac's Received lists, for selection: a received file or a recording (by path), or a link or text
/// (by id).
public enum ReceivedEntry: Hashable, Sendable {
    case file(String)
    case recording(String)
    case item(UUID)

    /// The file's path, for files and recordings.
    public var path: String? {
        switch self {
        case .file(let p), .recording(let p): p
        case .item: nil
        }
    }
}

/// Files or recordings taken off the Mac's lists (Remove from List, Clear). The files stay in their folder; only the
/// list forgets them. Saved with the app's settings as an array of paths.
public struct HiddenReceivedFiles: Sendable, Equatable {
    public private(set) var paths: Set<String>

    public init(paths: [String] = []) { self.paths = Set(paths) }

    /// For saving, in a stable order.
    public var array: [String] { paths.sorted() }

    public mutating func hide<S: Sequence>(_ paths: S) where S.Element == String { self.paths.formUnion(paths) }

    /// A file was saved at `path` again (the same name received later): it shows again.
    public mutating func unhide(_ path: String) { paths.remove(path) }

    /// Forgets paths whose files are gone, so a later file with the same name is listed.
    public mutating func prune(keeping existing: Set<String>) { paths.formIntersection(existing) }

    /// The files still listed.
    public func visible(_ files: [ReceivedFileInfo]) -> [ReceivedFileInfo] { files.filter { !paths.contains($0.path) } }
}

/// The words of Clear's confirmation: "Remove 3 files from the list?" with "The files stay in Finder.".
public enum ReceivedClearText {
    public static func question(files: Int, recordings: Int = 0, links: Int, texts: Int) -> String {
        var parts: [String] = []
        if files > 0 { parts.append(count(files, "file")) }
        if recordings > 0 { parts.append(count(recordings, "recording")) }
        if links > 0 { parts.append(count(links, "link")) }
        if texts > 0 { parts.append(count(texts, "text")) }
        let what: String
        switch parts.count {
        case 0: what = "nothing"
        case 1: what = parts[0]
        default: what = parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
        }
        return "Remove \(what) from the list?"
    }

    /// Said under the question when files (received files and recordings together) are in it; nil without files.
    public static func message(files: Int) -> String? {
        switch files {
        case 0: return nil
        case 1: return "The file stays in Finder."
        default: return "The files stay in Finder."
        }
    }

    /// "Move 3 files to the Trash?"
    public static func trashQuestion(files: Int) -> String { "Move \(count(files, "file")) to the Trash?" }

    private static func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }
}
