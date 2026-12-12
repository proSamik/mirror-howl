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
    /// Transfers the Mac holds now (`fileWait`): the target device is away. Sending waits until it is back.
    private var held: Set<UInt32> = []
    /// Transfers the Mac held at some point: their final answer may take up to the hold limit.
    private var everHeld: Set<UInt32> = []
    private var gates: [UInt32: CheckedContinuation<Void, Never>] = [:]
    /// Ids of links and texts being sent (the Mac's `fileWait` for one is its answer).
    private var items: Set<UInt32> = []
    /// Called with what to show while the Mac holds a file ("Waiting for iPhone: ...").
    private var onWait: [UInt32: (String) -> Void] = [:]

    private struct AckTimeout: Error {}

    /// A `fileAck` or `fileWait` frame (any thread is fine: it hops here).
    nonisolated func handle(_ frame: Frame) -> Bool {
        if frame.type == .fileWait, let wait = try? frame.decodeJSON(FileWait.self) {
            Task { @MainActor in self.waitChanged(wait) }
            return true
        }
        guard frame.type == .fileAck, let ack = try? frame.decodeJSON(FileAck.self) else { return false }
        Task { @MainActor in
            if self.sending.contains(ack.transferId) { self.earlyAcks[ack.transferId] = ack }
            self.held.remove(ack.transferId)
            self.gates.removeValue(forKey: ack.transferId)?.resume()
            self.acks.resolve(ack.transferId, ack)
        }
        return true
    }

    /// The Mac holds a transfer for an away device, or the device is back and the file goes on.
    private func waitChanged(_ wait: FileWait) {
        let id = wait.transferId
        guard sending.contains(id) else { return }
        if wait.waiting {
            held.insert(id)
            everHeld.insert(id)
            if items.contains(id) {
                // A link or text: the Mac has all of it and delivers it when the device is back. Done here.
                let ack = FileAck(transferId: id, ok: true, held: true)
                earlyAcks[id] = ack
                acks.resolve(id, ack)
            } else if let message = wait.message {
                onWait[id]?(message)
            }
        } else {
            held.remove(id)
            gates.removeValue(forKey: id)?.resume()
        }
    }

    /// Before each chunk: while the Mac holds this file, wait (the bytes go once the device is back).
    private func gate(_ id: UInt32) async {
        while held.contains(id), earlyAcks[id] == nil {
            await withCheckedContinuation { gates[id] = $0 }
        }
    }

    func failAll(_ error: Error) {
        acks.failAll(error)
        held.removeAll()
        for gate in gates.values { gate.resume() }
        gates.removeAll()
    }

    /// Sends one file to the Mac (or through it to `target`) and returns the answer. `progress` gets a percentage.
    /// `waiting` gets what to show while the Mac holds the file for an away device.
    func send(_ url: URL, over client: MirrorClient, to target: String? = nil, progress: @escaping (Int) -> Void,
              waiting: ((String) -> Void)? = nil) async throws -> FileAck {
        try await send(url, to: target, from: nil, fromName: nil, confirmer: "The Mac", via: { try await client.sendAsync($0) },
                       progress: progress, waiting: waiting)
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
        items.insert(id)
        defer { sending.remove(id); items.remove(id); held.remove(id); everHeld.remove(id); earlyAcks[id] = nil }
        try await via(.json(.shareItem, item, channel: .file))
        if let ack = earlyAcks[id] { return ack }
        return try await acks.wait(id, timeout: .seconds(30), timeoutError: MirrorClient.ClientError(message: "\(confirmer) did not confirm."))
    }

    private func send(_ url: URL, to target: String?, from: String?, fromName: String?, confirmer: String,
                      via: @escaping (Frame) async throws -> Void, progress: @escaping (Int) -> Void,
                      waiting: ((String) -> Void)? = nil) async throws -> FileAck {
        let id = nextId
        nextId &+= 1
        sending.insert(id)
        onWait[id] = waiting
        defer { sending.remove(id); earlyAcks[id] = nil; held.remove(id); everHeld.remove(id); onWait[id] = nil }
        do {
            try await FileSender.send(fileAt: url, transferId: id, contentType: UTType(filenameExtension: url.pathExtension)?.identifier,
                                      to: target, from: from, fromName: fromName,
                                      send: { frame in
                                          await self.gate(id)
                                          if let failed = self.earlyAcks[id], !failed.ok { throw FileTransferError(failed.error ?? "The file was not delivered.") }
                                          try await via(frame)
                                      },
                                      progress: { sent, total in progress(total > 0 ? Int(Double(sent) * 100 / Double(total)) : 100) })
        } catch {
            if let failed = earlyAcks[id], !failed.ok { return failed }
            throw error
        }
        // A relayed file is confirmed by the device that receives it, after the Mac passed on the last bytes. A file
        // the Mac holds for an away device may wait up to the hold limit first.
        let started = Date()
        while true {
            if let ack = earlyAcks[id] { return ack }
            do {
                return try await acks.wait(id, timeout: .seconds(target == nil ? 120 : 300), timeoutError: AckTimeout())
            } catch is AckTimeout {
                if everHeld.contains(id), Date().timeIntervalSince(started) < HoldNotices.holdLimit + 300 { continue }
                throw MirrorClient.ClientError(message: "\(confirmer) did not confirm \(url.lastPathComponent).")
            }
        }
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
