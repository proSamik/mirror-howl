import Foundation

/// Which device sent each file in the received folder, by file name (the folder is flat and names are unique there).
/// The Mac saves it with the app's settings so its device panels can list each device's own files after a restart.
public struct ReceivedOrigins: Codable, Sendable, Equatable {
    public struct Origin: Codable, Sendable, Equatable {
        public var deviceId: String
        public var deviceName: String

        public init(deviceId: String, deviceName: String) {
            self.deviceId = deviceId
            self.deviceName = deviceName
        }
    }

    /// File name to the device that sent it.
    public private(set) var byName: [String: Origin] = [:]
    /// The most names kept; the oldest go first when there are more.
    public static let limit = 1000
    /// Names in the order they were recorded, oldest first (for the limit).
    private var order: [String] = []

    public init() {}

    /// Remembers that `deviceId` sent the file saved as `name`. A name used again (the old file was deleted) moves to
    /// the newest device.
    public mutating func record(name: String, deviceId: String, deviceName: String) {
        order.removeAll { $0 == name }
        order.append(name)
        byName[name] = Origin(deviceId: deviceId, deviceName: deviceName)
        if order.count > Self.limit {
            for old in order.prefix(order.count - Self.limit) { byName[old] = nil }
            order.removeFirst(order.count - Self.limit)
        }
    }

    /// Forgets names whose files are gone from the folder.
    public mutating func prune(keeping names: Set<String>) {
        order.removeAll { !names.contains($0) }
        byName = byName.filter { names.contains($0.key) }
    }

    /// The files with their sender filled in where it is known.
    public func apply(to files: [ReceivedFileInfo]) -> [ReceivedFileInfo] {
        files.map { file in
            guard let origin = byName[file.name] else { return file }
            var f = file
            f.deviceId = origin.deviceId
            if f.from.isEmpty { f.from = origin.deviceName }
            return f
        }
    }

    /// What a device's panel shows: its own files, newest first, and the files with no known sender ("Earlier",
    /// received before senders were recorded), newest first. Files from other devices are left out.
    public static func panel(_ files: [ReceivedFileInfo], deviceId: String) -> (own: [ReceivedFileInfo], earlier: [ReceivedFileInfo]) {
        let sorted = files.sorted { $0.receivedAt > $1.receivedAt }
        return (sorted.filter { $0.deviceId == deviceId }, sorted.filter { $0.deviceId == nil })
    }

    // MARK: Saving

    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }

    /// Reads what `encoded()` wrote; empty when there is nothing or it can't be read.
    public static func decode(_ data: Data?) -> ReceivedOrigins {
        guard let data, let origins = try? JSONDecoder().decode(ReceivedOrigins.self, from: data) else { return ReceivedOrigins() }
        return origins
    }
}
