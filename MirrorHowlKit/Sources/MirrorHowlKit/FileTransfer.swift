import Foundation

/// A file is coming: sent before its chunks.
public struct FileBegin: Codable, Sendable, Equatable {
    public var transferId: UInt32
    public var name: String
    public var size: Int64
    /// Uniform type identifier, e.g. "public.png". Optional.
    public var contentType: String?
    /// Device → Mac: deliver this file to the connected device with this id instead of saving it (the Mac relays it).
    public var to: String?
    /// Who the file is from, when not the other end of the connection: the Mac sets it on a relayed file, and a device
    /// sets it on a direct link. The id and name of the sending device.
    public var from: String?
    public var fromName: String?

    public init(transferId: UInt32, name: String, size: Int64, contentType: String? = nil, to: String? = nil,
                from: String? = nil, fromName: String? = nil) {
        self.transferId = transferId
        self.name = name
        self.size = size
        self.contentType = contentType
        self.to = to
        self.from = from
        self.fromName = fromName
    }
}

public struct FileEnd: Codable, Sendable, Equatable {
    public var transferId: UInt32
    public init(transferId: UInt32) { self.transferId = transferId }
}

public struct FileAck: Codable, Sendable, Equatable {
    public var transferId: UInt32
    public var ok: Bool
    /// File name as saved by the receiver (it may differ to avoid overwriting).
    public var savedName: String?
    public var error: String?
    /// Never sent: the sender's own note that the Mac holds this link or text for an away device (`fileWait`).
    public var held: Bool?

    public init(transferId: UInt32, ok: Bool, savedName: String? = nil, error: String? = nil, held: Bool? = nil) {
        self.transferId = transferId
        self.ok = ok
        self.savedName = savedName
        self.error = error
        self.held = held
    }
}

public struct FileTransferError: Error, LocalizedError, Sendable, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum FileNames {
    /// A safe, single-component file name: no folders, no hidden files, no control characters.
    public static func sanitize(_ name: String) -> String {
        let last = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        var cleaned = String(last.unicodeScalars.filter { $0.value >= 0x20 && $0 != ":" }.map(Character.init))
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.isEmpty { cleaned = "File" }
        if cleaned.utf8.count > 200 {
            let ext = (cleaned as NSString).pathExtension
            let base = String((cleaned as NSString).deletingPathExtension.prefix(150))
            cleaned = ext.isEmpty ? base : "\(base).\(ext)"
        }
        return cleaned
    }

    /// `name`, or "name 2.ext", "name 3.ext"... so nothing is overwritten.
    public static func uniqueURL(in directory: URL, name: String, fileManager: FileManager = .default) -> URL {
        let safe = sanitize(name)
        var url = directory.appendingPathComponent(safe)
        let base = (safe as NSString).deletingPathExtension, ext = (safe as NSString).pathExtension
        var n = 2
        while fileManager.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return url
    }
}

/// Builds and parses chunk payloads (u32 transfer id, then bytes).
public enum FileChunk {
    public static func frame(transferId: UInt32, data: Data) -> Frame {
        var payload = Data(capacity: data.count + 4)
        payload.appendUInt32(transferId)
        payload.append(data)
        return Frame(type: .fileChunk, channel: .file, payload: payload)
    }

    public static func parse(_ payload: Data) throws -> (transferId: UInt32, data: Data) {
        var r = ByteReader(payload)
        guard let id = r.uint32() else { throw ProtocolError.truncatedPayload("file chunk") }
        return (id, r.rest())
    }
}

/// Sends one file as begin, chunks, end. Reads the file a chunk at a time, so size does not matter for memory.
public enum FileSender {
    public static func send(fileAt url: URL, name: String? = nil, transferId: UInt32, contentType: String? = nil,
                            to target: String? = nil, from: String? = nil, fromName: String? = nil,
                            chunkSize: Int = MirrorProtocol.fileChunkSize, maxSize: Int64 = MirrorProtocol.maxFileSize,
                            isolation: isolated (any Actor)? = #isolation,
                            send: (Frame) async throws -> Void,
                            progress: ((Int64, Int64) -> Void)? = nil) async throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
        if values.isDirectory == true { throw FileTransferError("\(url.lastPathComponent) is a folder. Send files, or zip the folder first.") }
        let size = Int64(values.fileSize ?? 0)
        guard size <= maxSize else { throw FileTransferError("\(url.lastPathComponent) is larger than the 2 GB limit.") }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        try await send(.json(.fileBegin, FileBegin(transferId: transferId, name: name ?? url.lastPathComponent, size: size, contentType: contentType,
                                                       to: target, from: from, fromName: fromName), channel: .file))
        var sent: Int64 = 0
        do {
            while sent < size {
                try Task.checkCancellation()
                guard let data = try handle.read(upToCount: chunkSize), !data.isEmpty else { break }
                try await send(FileChunk.frame(transferId: transferId, data: data))
                sent += Int64(data.count)
                progress?(sent, size)
            }
            guard sent == size else { throw FileTransferError("\(url.lastPathComponent) changed while it was being sent.") }
            try await send(.json(.fileEnd, FileEnd(transferId: transferId), channel: .file))
        } catch {
            try? await send(.json(.fileCancel, FileEnd(transferId: transferId), channel: .file))
            throw error
        }
    }
}

/// Receives files into a folder. Not thread safe: call it from one queue.
public final class FileReceiver {
    public enum Event: Equatable, Sendable {
        case started(FileBegin)
        case progress(transferId: UInt32, received: Int64, total: Int64)
        /// Saved. Send `ack` back to the sender.
        case finished(FileBegin, URL, ack: FileAck)
        /// Failed. Send `ack` back to the sender (nil when the sender cancelled).
        case failed(transferId: UInt32, name: String, error: String, ack: FileAck?)
    }

    private struct Active {
        var begin: FileBegin
        var handle: FileHandle
        var partialURL: URL
        var received: Int64
        var lastReported: Int64
    }

    public let directory: URL
    public let maxSize: Int64
    public var maxConcurrent = 4
    private var active: [UInt32: Active] = [:]
    private let fileManager = FileManager.default

    public init(directory: URL, maxSize: Int64 = MirrorProtocol.maxFileSize) {
        self.directory = directory
        self.maxSize = maxSize
    }

    deinit { cancelAll() }

    /// Handles one file frame. Returns what happened, if anything worth reporting.
    public func handle(_ frame: Frame) -> Event? {
        switch frame.type {
        case .fileBegin:
            guard let begin = try? frame.decodeJSON(FileBegin.self) else { return nil }
            return start(begin)
        case .fileChunk:
            guard let (id, data) = try? FileChunk.parse(frame.payload), var t = active[id] else { return nil }
            t.received += Int64(data.count)
            guard t.received <= t.begin.size else {
                return fail(id, "More data arrived than announced.")
            }
            do { try t.handle.write(contentsOf: data) } catch {
                return fail(id, "Could not write the file: \(error.localizedDescription)")
            }
            active[id] = t
            // Report about every 1% (and at least every 4 MB) so the UI is not flooded.
            let step = max(t.begin.size / 100, 4 * 1024 * 1024)
            if t.received - t.lastReported >= step || t.received == t.begin.size {
                active[id]?.lastReported = t.received
                return .progress(transferId: id, received: t.received, total: t.begin.size)
            }
            return nil
        case .fileEnd:
            guard let end = try? frame.decodeJSON(FileEnd.self), let t = active.removeValue(forKey: end.transferId) else { return nil }
            try? t.handle.close()
            guard t.received == t.begin.size else {
                try? fileManager.removeItem(at: t.partialURL)
                let message = "The file arrived incomplete (\(t.received) of \(t.begin.size) bytes)."
                return .failed(transferId: end.transferId, name: t.begin.name, error: message, ack: FileAck(transferId: end.transferId, ok: false, error: message))
            }
            let final = FileNames.uniqueURL(in: directory, name: t.begin.name)
            do {
                try fileManager.moveItem(at: t.partialURL, to: final)
            } catch {
                try? fileManager.removeItem(at: t.partialURL)
                let message = "Could not save the file: \(error.localizedDescription)"
                return .failed(transferId: end.transferId, name: t.begin.name, error: message, ack: FileAck(transferId: end.transferId, ok: false, error: message))
            }
            return .finished(t.begin, final, ack: FileAck(transferId: end.transferId, ok: true, savedName: final.lastPathComponent))
        case .fileCancel:
            guard let end = try? frame.decodeJSON(FileEnd.self), let t = active.removeValue(forKey: end.transferId) else { return nil }
            try? t.handle.close()
            try? fileManager.removeItem(at: t.partialURL)
            return .failed(transferId: end.transferId, name: t.begin.name, error: "The sender cancelled.", ack: nil)
        default:
            return nil
        }
    }

    private func start(_ begin: FileBegin) -> Event {
        func reject(_ message: String) -> Event {
            .failed(transferId: begin.transferId, name: begin.name, error: message, ack: FileAck(transferId: begin.transferId, ok: false, error: message))
        }
        guard begin.size >= 0, begin.size <= maxSize else { return reject("The file is larger than the 2 GB limit.") }
        guard active[begin.transferId] == nil else { return reject("A transfer with this id is already running.") }
        guard active.count < maxConcurrent else { return reject("Too many files at once. Try again when the others are done.") }
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            if let free = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
               free < begin.size + 50 * 1024 * 1024 {
                return reject("Not enough free space for \(FileNames.sanitize(begin.name)).")
            }
            let partial = directory.appendingPathComponent(".incoming-\(begin.transferId)-\(UUID().uuidString)")
            guard fileManager.createFile(atPath: partial.path, contents: nil) else { return reject("Could not create the file.") }
            let handle = try FileHandle(forWritingTo: partial)
            active[begin.transferId] = Active(begin: begin, handle: handle, partialURL: partial, received: 0, lastReported: 0)
            return .started(begin)
        } catch {
            return reject("Could not create the file: \(error.localizedDescription)")
        }
    }

    private func fail(_ id: UInt32, _ message: String) -> Event? {
        guard let t = active.removeValue(forKey: id) else { return nil }
        try? t.handle.close()
        try? fileManager.removeItem(at: t.partialURL)
        return .failed(transferId: id, name: t.begin.name, error: message, ack: FileAck(transferId: id, ok: false, error: message))
    }

    /// Drops every partial file (connection lost).
    public func cancelAll() {
        for t in active.values {
            try? t.handle.close()
            try? fileManager.removeItem(at: t.partialURL)
        }
        active.removeAll()
    }

    public var activeCount: Int { active.count }
}

/// A file received by the Mac or the iPad, for lists and the `list_received_files` tool.
public struct ReceivedFileInfo: Codable, Sendable, Equatable, Identifiable {
    public var id: String { path }
    public var name: String
    public var path: String
    public var size: Int64
    public var receivedAt: Date
    /// The sending device's name ("" when not known: files received before origins were recorded).
    public var from: String
    /// The sending device's id, when known (the Mac's device panels list only their own device's files).
    public var deviceId: String?

    public init(name: String, path: String, size: Int64, receivedAt: Date, from: String, deviceId: String? = nil) {
        self.name = name
        self.path = path
        self.size = size
        self.receivedAt = receivedAt
        self.from = from
        self.deviceId = deviceId
    }
}
