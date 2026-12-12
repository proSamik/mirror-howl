import Foundation

// Waiting for a device (docs/file-sharing.md): a file, link or text sent through the Mac to a paired device whose app
// is not connected is held by the Mac for up to 10 minutes and delivered when the app connects. Links and texts are
// kept in the Mac's memory; a file's bytes are not: the sender is told to wait (`fileWait`) and goes on once the
// device is back, so only what was already on its way when the wait began is buffered. Nothing is written to disk.

// MARK: - Messages

/// Mac → sender: the target is away and the Mac holds this transfer or item (`waiting`), or the target is back and the
/// file goes on (`!waiting`). `message` is what the sender shows while it waits.
public struct FileWait: Codable, Sendable, Equatable {
    /// The sender's transfer id (or `itemId`).
    public var transferId: UInt32
    public var waiting: Bool
    public var message: String?

    public init(transferId: UInt32, waiting: Bool, message: String? = nil) {
        self.transferId = transferId
        self.waiting = waiting
        self.message = message
    }
}

/// What arrived, in words people read in notifications: "realme sent you a photo".
public enum ItemNoticeKind: String, Codable, Sendable, CaseIterable {
    case file, photo, link, text

    /// A file is a photo when its name or type says image (photos and screenshots); anything else is a file.
    public static func of(fileName: String, contentType: String? = nil) -> ItemNoticeKind {
        let ext = (fileName as NSString).pathExtension.lowercased()
        let images: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp", "tif", "tiff", "bmp", "dng", "avif"]
        if images.contains(ext) { return .photo }
        if let t = contentType?.lowercased(), t.hasPrefix("image/") || t.hasPrefix("public.jpeg") || t.hasPrefix("public.png")
            || t.hasPrefix("public.heic") || t == "public.image" { return .photo }
        return .file
    }

    public static func of(_ kind: ShareItemKind) -> ItemNoticeKind { kind == .link ? .link : .text }

    /// "a photo", "a file", "a link", "text".
    public var phrase: String {
        switch self {
        case .file: "a file"
        case .photo: "a photo"
        case .link: "a link"
        case .text: "text"
        }
    }

    /// A kind this build does not know reads as a file.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ItemNoticeKind(rawValue: raw) ?? .file
    }
}

/// Mac → broadcast extension: the Mac holds something for this device while its app is not connected. The extension
/// shows "realme sent you a photo. Open Mirror Howl to receive it."
public struct ItemWaiting: Codable, Sendable, Equatable {
    public var fromName: String
    public var kind: ItemNoticeKind
    /// The file's name, a link's title or host, or the start of a text.
    public var name: String?

    public init(fromName: String, kind: ItemNoticeKind, name: String? = nil) {
        self.fromName = fromName
        self.kind = kind
        self.name = name
    }
}

/// The words for waiting and receiving, the same on every device (Android has the same strings).
public enum HoldNotices {
    /// How long the Mac holds something for an away device.
    public static let holdLimit: TimeInterval = 10 * 60

    /// Under an away device in "Send to".
    public static func openToReceive(_ device: String) -> String { "Open Mirror Howl on \(device) to receive" }

    /// The sender's status while the Mac holds its file.
    public static func waiting(_ device: String) -> String { "Waiting for \(device): open Mirror Howl on \(device) to receive." }

    /// The sender's status after the Mac took a link or text for an away device.
    public static func heldItem(_ device: String) -> String { "\(device) gets it when Mirror Howl opens there (within 10 minutes)." }

    /// The device did not come back in time, or the Mac could not hold more.
    public static func notOpen(_ device: String) -> String { "\(device) isn't open. Ask them to open Mirror Howl, then send again." }

    /// Notification title on the receiving device: "realme sent you a photo".
    public static func sentYou(_ from: String, _ kind: ItemNoticeKind) -> String { "\(from) sent you \(kind.phrase)" }

    /// The broadcast extension's notification body: the app must open for the item to arrive.
    public static let openToReceiveIt = "Open Mirror Howl to receive it."
}

// MARK: - What the Mac holds

/// The Mac's held transfers and items, by recipient device. Pure bookkeeping (the relay sends the frames); every limit
/// keeps memory bounded: at most `maxEntries` held at once, and file bytes buffered only up to the caps (the caller
/// pauses reading the sender beyond them).
public struct RelayHolds: Sendable {
    public enum Content: Sendable, Equatable {
        /// A link or text, as the sender sent it.
        case item(ShareItem)
        /// A file's start; its bytes stream from the sender once the recipient is back.
        case file(FileBegin)
    }

    public struct Entry: Sendable, Equatable, Identifiable {
        public let id: Int
        /// The receiving device's id.
        public let recipient: String
        /// The sending connection (its key in the relay) and the sender's transfer id or item id.
        public let sender: String
        public let senderTransferId: UInt32
        public let senderDeviceId: String?
        public let senderName: String
        public let heldAt: Date
        public let content: Content
        /// File bytes that arrived before the sender began to wait, in order.
        public internal(set) var chunks: [Data] = []
        /// The sender's `fileEnd` already arrived.
        public internal(set) var ended = false

        public init(id: Int, recipient: String, sender: String, senderTransferId: UInt32, senderDeviceId: String?, senderName: String,
                    heldAt: Date, content: Content) {
            self.id = id
            self.recipient = recipient
            self.sender = sender
            self.senderTransferId = senderTransferId
            self.senderDeviceId = senderDeviceId
            self.senderName = senderName
            self.heldAt = heldAt
            self.content = content
        }

        public var bufferedBytes: Int { chunks.reduce(0) { $0 + $1.count } }
        public var isFile: Bool { if case .file = content { true } else { false } }

        /// For notifications: what it is and its name.
        public var kind: ItemNoticeKind {
            switch content {
            case .item(let item): .of(item.kind)
            case .file(let begin): .of(fileName: begin.name, contentType: begin.contentType)
            }
        }

        public var title: String {
            switch content {
            case .item(let item): ShareItems.headline(item.kind, text: item.text, title: item.title)
            case .file(let begin): begin.name
            }
        }
    }

    public var maxAge: TimeInterval = HoldNotices.holdLimit
    public var maxEntries = 64
    public var maxBufferedPerFile = 16 * 1024 * 1024
    public var maxBufferedTotal = 64 * 1024 * 1024

    public private(set) var entries: [Entry] = []
    private var nextId = 1

    public init() {}

    public var bufferedBytes: Int { entries.reduce(0) { $0 + $1.bufferedBytes } }

    public func count(for recipient: String) -> Int { entries.filter { $0.recipient == recipient }.count }

    public func isHolding(sender: String, transferId: UInt32) -> Bool { index(sender, transferId) != nil }

    /// Holds a file or item for `recipient`. Nil when the Mac holds as much as it may (the sender is told no).
    public mutating func hold(_ content: Content, for recipient: String, sender: String, senderTransferId: UInt32,
                              senderDeviceId: String?, senderName: String, now: Date = Date()) -> Entry? {
        guard entries.count < maxEntries, index(sender, senderTransferId) == nil else { return nil }
        let entry = Entry(id: nextId, recipient: recipient, sender: sender, senderTransferId: senderTransferId,
                          senderDeviceId: senderDeviceId, senderName: senderName, heldAt: now, content: content)
        nextId += 1
        entries.append(entry)
        return entry
    }

    public enum ChunkResult: Sendable, Equatable {
        /// Not a held transfer: the relay handles it as before.
        case notHeld
        case held
        /// Kept, but over a cap: stop reading the sender until the transfer is released or dropped.
        case overLimit
    }

    /// File bytes for a held transfer (sent before the sender saw `fileWait`).
    public mutating func chunk(sender: String, transferId: UInt32, data: Data) -> ChunkResult {
        guard let i = index(sender, transferId), entries[i].isFile else { return .notHeld }
        entries[i].chunks.append(data)
        return entries[i].bufferedBytes > maxBufferedPerFile || bufferedBytes > maxBufferedTotal ? .overLimit : .held
    }

    /// The sender's `fileEnd` for a held transfer. False when it is not held.
    public mutating func end(sender: String, transferId: UInt32) -> Bool {
        guard let i = index(sender, transferId) else { return false }
        entries[i].ended = true
        return true
    }

    /// The sender's `fileCancel`: the held transfer is gone.
    public mutating func cancel(sender: String, transferId: UInt32) -> Entry? {
        guard let i = index(sender, transferId) else { return nil }
        return entries.remove(at: i)
    }

    /// The recipient's app connected: everything held for it, oldest first, no longer held.
    public mutating func release(_ recipient: String) -> [Entry] {
        let out = entries.filter { $0.recipient == recipient }
        entries.removeAll { $0.recipient == recipient }
        return out
    }

    /// A sending connection closed: its held files cannot stream any more and are dropped. Its links and texts stay
    /// (the Mac has all of them).
    public mutating func dropSender(_ sender: String) -> [Entry] {
        let out = entries.filter { $0.sender == sender && $0.isFile }
        entries.removeAll { $0.sender == sender && $0.isFile }
        return out
    }

    /// The paired device was forgotten: nothing is kept for it.
    public mutating func dropRecipient(_ recipient: String) -> [Entry] { release(recipient) }

    /// Held longer than `maxAge`: no longer held (the senders still connected are told).
    public mutating func expire(now: Date = Date()) -> [Entry] {
        let out = entries.filter { now.timeIntervalSince($0.heldAt) >= maxAge }
        entries.removeAll { now.timeIntervalSince($0.heldAt) >= maxAge }
        return out
    }

    private func index(_ sender: String, _ transferId: UInt32) -> Int? {
        entries.firstIndex { $0.sender == sender && $0.senderTransferId == transferId }
    }
}
