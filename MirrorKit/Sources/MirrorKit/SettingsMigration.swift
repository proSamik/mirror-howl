import Foundation

/// Merging settings from the old sandbox container into the app's normal preferences (the Mac app was sandboxed
/// before; unsandboxed it reads ~/Library/Preferences, which starts empty).
public enum SettingsMigration {
    /// Keys a fresh launch makes up by itself (so the old value is the one the user relies on, e.g. the MCP token
    /// already pasted into agents).
    public static let preferOld: Set<String> = ["mcpToken"]

    /// The keys to write into the new preferences, with their values: every old key the new preferences lack, plus the
    /// `preferOld` keys. Everything else already set in the new preferences wins.
    public static func merge<V>(old: [String: V], new: [String: V], preferOld: Set<String> = preferOld) -> [String: V] {
        var out: [String: V] = [:]
        for (k, v) in old where new[k] == nil || preferOld.contains(k) { out[k] = v }
        return out
    }
}
