import Foundation

/// Keyboard shortcuts for a device window. All are Control-Command plus a letter: plain Command combos belong to the
/// Mac and its apps (⌘1 tabs, ⌘S save, ⌘R reload, ⌘H hide), and everything else is typed into the device.
public enum DeviceShortcut: String, CaseIterable, Sendable {
    case home, appSwitcher, spotlight, rotate, screenshot, screenCamera, controlCenter, notificationCenter, lock, back

    /// Control-Command combos macOS or most apps already use: Lock Screen (Q), Enter Full Screen (F), Emoji &
    /// Symbols (Space), Look Up (D).
    public static let reserved: Set<Character> = ["q", "f", " ", "d"]

    public var key: Character {
        switch self {
        case .home: "h"
        case .appSwitcher: "a"
        case .spotlight: "k"
        case .rotate: "r"
        case .screenshot: "s"
        case .screenCamera: "c"
        case .controlCenter: "o"
        case .notificationCenter: "n"
        case .lock: "l"
        case .back: "b"
        }
    }

    public var title: String {
        switch self {
        case .home: "Home Screen"
        case .appSwitcher: "App Switcher"
        case .spotlight: "Spotlight"
        case .rotate: "Rotate"
        case .screenshot: "Screenshot"
        case .screenCamera: "Screen or Camera"
        case .controlCenter: "Control Center"
        case .notificationCenter: "Notification Center"
        case .lock: "Lock Device"
        case .back: "Back"
        }
    }

    /// "⌃⌘H", as menus show it.
    public var symbols: String { "⌃⌘" + String(key).uppercased() }
    /// Tooltip text: "Home Screen  ⌃⌘H".
    public var help: String { "\(title)  \(symbols)" }
}
