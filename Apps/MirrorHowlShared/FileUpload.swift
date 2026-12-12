import Foundation
import UniformTypeIdentifiers
import MirrorHowlKit

/// Sends files and waits for each one's ack: to the Mac, to another device through the Mac (`to`), or to another
/// device over a direct link. Used by the app and the share extension.
@MainActor
final class FileUploader {
    private let acks = PendingReplies<FileAck>()
    private var nextId: UInt32 = 1
    /// Acks that came before `send` waits for them. A failure while the file still goes out (the target went away)
    /// stops the sending at once.
    private var earlyAcks: [UInt32: FileAck] = [:]
    private var sending: Set<UInt32> = []

    /// A `fileAck` frame (any thread is fine: it hops here).
    nonisolated func handle(_ frame: Frame) -> Bool {
        guard frame.type == .fileAck, let ack = try? frame.decodeJSON(FileAck.self) else { return false }
        Task { @MainActor in
            if self.sending.contains(ack.transferId) { self.earlyAcks[ack.transferId] = ack }
            self.acks.resolve(ack.transferId, ack)
        }
        return true
    }

    func failAll(_ error: Error) { acks.failAll(error) }

    /// Sends one file to the Mac (or through it to `target`) and returns the answer. `progress` gets a percentage.
    func send(_ url: URL, over client: MirrorClient, to target: String? = nil, progress: @escaping (Int) -> Void) async throws -> FileAck {
        try await send(url, to: target, from: nil, fromName: nil, confirmer: "The Mac", via: { try await client.sendAsync($0) }, progress: progress)
    }

    /// Sends one file over a direct link to another device.
    func send(_ url: URL, over session: PeerSession, from me: (id: String, name: String), progress: @escaping (Int) -> Void) async throws -> FileAck {
        try await send(url, to: nil, from: me.id, fromName: me.name, confirmer: session.peer?.name ?? "The other device",
                       via: { try await session.sendAsync($0) }, progress: progress)
    }

    /// Sends a link or text (to the Mac, through it with `item.to`, or on a direct link) and returns the answer.
    func send(_ item: ShareItem, via: @escaping (Frame) async throws -> Void, confirmer: String) async throws -> FileAck {
        var item = item
        item.itemId = nextId
        nextId &+= 1
        let id = item.itemId
        sending.insert(id)
        defer { sending.remove(id); earlyAcks[id] = nil }
        try await via(.json(.shareItem, item, channel: .file))
        if let ack = earlyAcks[id] { return ack }
        return try await acks.wait(id, timeout: .seconds(30), timeoutError: MirrorClient.ClientError(message: "\(confirmer) did not confirm."))
    }

    private func send(_ url: URL, to target: String?, from: String?, fromName: String?, confirmer: String,
                      via: @escaping (Frame) async throws -> Void, progress: @escaping (Int) -> Void) async throws -> FileAck {
        let id = nextId
        nextId &+= 1
        sending.insert(id)
        defer { sending.remove(id); earlyAcks[id] = nil }
        do {
            try await FileSender.send(fileAt: url, transferId: id, contentType: UTType(filenameExtension: url.pathExtension)?.identifier,
                                      to: target, from: from, fromName: fromName,
                                      send: { frame in
                                          if let failed = self.earlyAcks[id], !failed.ok { throw FileTransferError(failed.error ?? "The file was not delivered.") }
                                          try await via(frame)
                                      },
                                      progress: { sent, total in progress(total > 0 ? Int(Double(sent) * 100 / Double(total)) : 100) })
        } catch {
            if let failed = earlyAcks[id], !failed.ok { return failed }
            throw error
        }
        if let ack = earlyAcks[id] { return ack }
        // A relayed file is confirmed by the device that receives it, after the Mac passed on the last bytes.
        return try await acks.wait(id, timeout: .seconds(target == nil ? 120 : 300),
                                   timeoutError: MirrorClient.ClientError(message: "\(confirmer) did not confirm \(url.lastPathComponent)."))
    }
}

/// Shared or dropped items (Photos, Files, other apps) as temporary files with their names. On the main actor, where
/// the item providers come from.
@MainActor
enum SharedItems {
    /// Copies each item to its own temporary folder; skips what has no file form. Delete with `cleanUp`.
    static func load(_ providers: [NSItemProvider]) async -> [URL] {
        var out: [URL] = []
        for provider in providers {
            // The most specific type first (a photo is also "data"); movies and images before generic files.
            let preferred = [UTType.movie, .image, .item].first { t in provider.registeredContentTypes.contains { $0.conforms(to: t) } }
            guard let type = preferred.flatMap({ t in provider.registeredContentTypes.first { $0.conforms(to: t) } }) else { continue }
            if let url = try? await copy(provider, type: type) { out.append(url) }
        }
        return out
    }

    /// Links and text in what was shared (Safari and Chrome share a URL, Notes shares text); the rest are files.
    static func split(_ providers: [NSItemProvider]) async -> (files: [NSItemProvider], texts: [String]) {
        var files: [NSItemProvider] = [], texts: [String] = []
        for provider in providers {
            let fileLike = [UTType.fileURL, .image, .movie, .pdf].contains { provider.hasItemConformingToTypeIdentifier($0.identifier) }
            if !fileLike, provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
               let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL, !url.isFileURL {
                texts.append(url.absoluteString)
            } else if !fileLike, provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                      let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String {
                texts.append(text)
            } else {
                files.append(provider)
            }
        }
        return (files, texts)
    }

    static func cleanUp(_ urls: [URL]) {
        for url in urls { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }

    private static func copy(_ provider: NSItemProvider, type: UTType) async throws -> URL {
        let suggested = provider.suggestedName
        return try await withCheckedThrowingContinuation { cont in
            // The provider's file is only valid inside the handler: copy it out there.
            _ = provider.loadFileRepresentation(for: type, openInPlace: false) { file, _, error in
                guard let file else { cont.resume(throwing: error ?? CocoaError(.fileReadUnknown)); return }
                do {
                    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    var name = suggested ?? file.deletingPathExtension().lastPathComponent
                    let ext = file.pathExtension.isEmpty ? (type.preferredFilenameExtension ?? "") : file.pathExtension
                    if (name as NSString).pathExtension.isEmpty, !ext.isEmpty { name += "." + ext }
                    let dest = dir.appendingPathComponent(FileNames.sanitize(name))
                    try FileManager.default.copyItem(at: file, to: dest)
                    cont.resume(returning: dest)
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}
