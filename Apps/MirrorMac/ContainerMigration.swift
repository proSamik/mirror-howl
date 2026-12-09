import Foundation
import os
import MirrorKit

/// One-time move of settings from the old App Sandbox container (the Mac app was sandboxed until fast touch needed it
/// not to be). Copies the paired devices and their tokens, the MCP token, zoom, presets and everything else into the
/// normal preferences, and Application Support files without overwriting. Never deletes anything: the container stays.
enum ContainerMigration {
    static let doneKey = "migratedFromContainer"
    private static let log = Logger(subsystem: "DeviceMirroring", category: "migration")

    static func runIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: doneKey) == nil, let bundleID = Bundle.main.bundleIdentifier else { return }
        let home = realHome()
        let container = home.appendingPathComponent("Library/Containers/\(bundleID)/Data", isDirectory: true)
        var copied = 0

        let plist = container.appendingPathComponent("Library/Preferences/\(bundleID).plist")
        if let data = try? Data(contentsOf: plist),
           let old = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
            let current = defaults.persistentDomain(forName: bundleID) ?? [:]
            let write = SettingsMigration.merge(old: old, new: current)
            for (k, v) in write { defaults.set(v, forKey: k) }
            copied = write.count
        }

        // Application Support files (e.g. anything the app kept there), without overwriting.
        let oldSupport = container.appendingPathComponent("Library/Application Support/Device Mirroring", isDirectory: true)
        let newSupport = home.appendingPathComponent("Library/Application Support/Device Mirroring", isDirectory: true)
        var files = 0
        if let items = FileManager.default.enumerator(at: oldSupport, includingPropertiesForKeys: [.isDirectoryKey]) {
            for case let url as URL in items {
                let relative = url.path.replacingOccurrences(of: oldSupport.path + "/", with: "")
                let target = newSupport.appendingPathComponent(relative)
                if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    try? FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                } else if !FileManager.default.fileExists(atPath: target.path) {
                    try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if (try? FileManager.default.copyItem(at: url, to: target)) != nil { files += 1 }
                }
            }
        }

        defaults.set(true, forKey: doneKey)
        log.info("moved \(copied) settings and \(files) files from the old sandbox container (left in place)")
    }

    /// The user's real home folder (not a container).
    static func realHome() -> URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { return URL(fileURLWithPath: String(cString: dir), isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser
    }
}
