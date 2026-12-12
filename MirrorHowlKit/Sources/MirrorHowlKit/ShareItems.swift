import Foundation

// Links and text, shared like AirDrop (docs/file-sharing.md, "Links and text"). They travel as one `shareItem` frame on
// the file channel, to the Mac, through it, or over a direct link, and are answered with `fileAck`.

public enum ShareItemKind: String, Codable, Sendable, CaseIterable {
    case link, text
}

/// A link (`text` is the URL) or some plain text.
public struct ShareItem: Codable, Sendable, Equatable {
    /// Answered with `fileAck` for this id (the same id space as the sender's file transfers).
    public var itemId: UInt32
    public var kind: ShareItemKind
    public var text: String
    /// A page title for a link, when the sharing app gave one.
    public var title: String?
    /// As in `FileBegin`: device to Mac, pass it on to this device.
    public var to: String?
    /// As in `FileBegin`: who it is from, when not the other end of the connection.
    public var from: String?
    public var fromName: String?

    public init(itemId: UInt32, kind: ShareItemKind, text: String, title: String? = nil, to: String? = nil, from: String? = nil, fromName: String? = nil) {
        self.itemId = itemId
        self.kind = kind
        self.text = text
        self.title = title
        self.to = to
        self.from = from
        self.fromName = fromName
    }
}

public enum ShareItems {
    /// Larger text is refused (UTF-8 bytes).
    public static let maxTextBytes = 100 * 1024

    /// A link or text for what a share sheet gave: one http(s) URL alone is a link, anything else is text.
    public static func make(itemId: UInt32, text raw: String, title: String? = nil) -> ShareItem {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLink = !text.contains(where: \.isWhitespace) && webURL(text) != nil
        return ShareItem(itemId: itemId, kind: isLink ? .link : .text, text: isLink ? text : raw, title: title)
    }

    /// Why this item can't be taken, or nil.
    public static func problem(_ item: ShareItem) -> String? {
        if item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Nothing to share." }
        if item.text.utf8.count > maxTextBytes { return "The text is larger than 100 KB." }
        if (item.title?.utf8.count ?? 0) > 2048 { return "The title is too long." }
        return nil
    }

    /// The URL to open automatically: only http and https links. Anything else is shown, never opened by itself.
    public static func webURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// One line for lists: a link's title or host, the start of a text.
    public static func headline(_ kind: ShareItemKind, text: String, title: String?) -> String {
        switch kind {
        case .link:
            if let title, !title.isEmpty { return title }
            return URL(string: text)?.host ?? text
        case .text:
            let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
            return line.count > 80 ? String(line.prefix(80)) + "…" : line
        }
    }
}

/// A link or text a device received, for the Received lists.
public struct ReceivedShareItem: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var kind: ShareItemKind
    public var text: String
    public var title: String?
    /// The sending device's name and id.
    public var from: String
    public var deviceId: String?
    public var receivedAt: Date

    public init(id: UUID = UUID(), kind: ShareItemKind, text: String, title: String? = nil, from: String, deviceId: String? = nil, receivedAt: Date = Date()) {
        self.id = id
        self.kind = kind
        self.text = text
        self.title = title
        self.from = from
        self.deviceId = deviceId
        self.receivedAt = receivedAt
    }

    public var headline: String { ShareItems.headline(kind, text: text, title: title) }
}

/// The latest received links and texts, newest first, at most `limit`.
public struct ReceivedShareItems: Codable, Sendable, Equatable {
    public private(set) var items: [ReceivedShareItem] = []
    public static let limit = 100

    public init() {}

    public mutating func add(_ item: ReceivedShareItem) {
        items.insert(item, at: 0)
        if items.count > Self.limit { items.removeLast(items.count - Self.limit) }
    }

    public mutating func remove(id: UUID) { items.removeAll { $0.id == id } }

    /// Takes these links and texts off the list (Remove from List on a selection, Clear).
    public mutating func remove(ids: Set<UUID>) { items.removeAll { ids.contains($0.id) } }

    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }
    public static func decode(_ data: Data?) -> ReceivedShareItems {
        guard let data, let v = try? JSONDecoder().decode(ReceivedShareItems.self, from: data) else { return ReceivedShareItems() }
        return v
    }
}
