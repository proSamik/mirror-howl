import Foundation

/// One row of the Mac's Received lists, for selection: a received file or a recording (by path), or a link or text
/// (by id).
public enum ReceivedEntry: Hashable, Sendable {
    case file(String)
    case recording(String)
    /// A screenshot Mirror Howl saved in the Mac's screenshot folder.
    case screenshot(String)
    case item(UUID)

    /// The file's path, for files and recordings.
    public var path: String? {
        switch self {
        case .file(let p), .recording(let p), .screenshot(let p): p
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

/// Screenshots Mirror Howl saved, newest first, saved with the settings. They go to the Mac's own screenshot folder
/// (Desktop unless changed), where the person's other screenshots are too, so only these are listed, never the whole
/// folder. Remove from List forgets one here; its file stays.
public struct TakenScreenshots: Codable, Sendable, Equatable {
    public private(set) var files: [ReceivedFileInfo]
    /// The most kept; the oldest are forgotten first.
    public static let limit = 500

    public init(files: [ReceivedFileInfo] = []) { self.files = files }

    /// A screenshot was saved: first in the list.
    public mutating func add(_ file: ReceivedFileInfo) {
        files.removeAll { $0.path == file.path }
        files.insert(file, at: 0)
        if files.count > Self.limit { files.removeLast(files.count - Self.limit) }
    }

    /// Takes these off the list (the files stay).
    public mutating func remove(_ paths: Set<String>) { files.removeAll { paths.contains($0.path) } }

    /// Forgets screenshots whose files were moved or deleted in Finder.
    public mutating func prune(exists: (String) -> Bool) { files.removeAll { !exists($0.path) } }

    public func encoded() -> Data? { try? JSONEncoder().encode(files) }

    public static func decode(_ data: Data?) -> TakenScreenshots {
        TakenScreenshots(files: data.flatMap { try? JSONDecoder().decode([ReceivedFileInfo].self, from: $0) } ?? [])
    }
}

/// The words of Clear's confirmation: "Remove 3 files from the list?" with "The files stay in Finder.".
public enum ReceivedClearText {
    public static func question(files: Int, recordings: Int = 0, screenshots: Int = 0, links: Int, texts: Int) -> String {
        var parts: [String] = []
        if files > 0 { parts.append(count(files, "file")) }
        if recordings > 0 { parts.append(count(recordings, "recording")) }
        if screenshots > 0 { parts.append(count(screenshots, "screenshot")) }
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
