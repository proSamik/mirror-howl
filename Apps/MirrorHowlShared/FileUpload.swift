import Foundation
import UniformTypeIdentifiers
import MirrorHowlKit

/// Sends files to the Mac over a connection and waits for each one's ack. Used by the app and the share extension.
@MainActor
final class FileUploader {
    private let acks = PendingReplies<FileAck>()
    private var nextId: UInt32 = 1

    /// A `fileAck` frame from the Mac (any thread is fine: it hops here).
    nonisolated func handle(_ frame: Frame) -> Bool {
        guard frame.type == .fileAck, let ack = try? frame.decodeJSON(FileAck.self) else { return false }
        Task { @MainActor in self.acks.resolve(ack.transferId, ack) }
        return true
    }

    func failAll(_ error: Error) { acks.failAll(error) }

    /// Sends one file and returns the Mac's answer. `progress` gets a percentage.
    func send(_ url: URL, over client: MirrorClient, progress: @escaping (Int) -> Void) async throws -> FileAck {
        let id = nextId
        nextId &+= 1
        try await FileSender.send(fileAt: url, transferId: id, contentType: UTType(filenameExtension: url.pathExtension)?.identifier,
                                  send: { try await client.sendAsync($0) },
                                  progress: { sent, total in progress(total > 0 ? Int(Double(sent) * 100 / Double(total)) : 100) })
        return try await acks.wait(id, timeout: .seconds(120),
                                   timeoutError: MirrorClient.ClientError(message: "The Mac did not confirm \(url.lastPathComponent)."))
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
