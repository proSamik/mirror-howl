import Foundation

/// Keyboard modifiers, as HID keyboard usages (page 0x07, the left-hand keys).
public enum KeyModifier: String, Sendable, CaseIterable {
    case shift, control, option, command

    public var usage: Int {
        switch self {
        case .control: return 0xE0
        case .shift: return 0xE1
        case .option: return 0xE2
        case .command: return 0xE3
        }
    }
}

/// One key press: the modifiers go down, the key goes down and up, the modifiers go up.
public struct KeyStroke: Sendable, Equatable {
    /// HID keyboard usage (page 0x07), e.g. 0x04 for A.
    public var usage: Int
    /// Modifier usages held while the key is pressed.
    public var modifiers: [Int]
    public init(usage: Int, modifiers: [Int] = []) { self.usage = usage; self.modifiers = modifiers }
}

/// Text and shortcuts as HID keyboard presses, sent through CoreDevice's Indigo service as button events on the
/// keyboard usage page (measured on iPadOS and iOS 27: no media session needed, unlike the universal HID keyboard).
/// The device turns key presses into characters with its hardware keyboard layout, so this map is the US layout.
public enum HIDKeyboard {
    public static let usagePage = 0x07

    /// US layout: character to (usage, needs Shift). From the HID usage tables; pymobiledevice3's hid_service.py
    /// uses the same map.
    static let map: [Character: (Int, Bool)] = {
        var m: [Character: (Int, Bool)] = [:]
        for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() {
            m[c] = (0x04 + i, false)
            m[Character(c.uppercased())] = (0x04 + i, true)
        }
        for (i, c) in "1234567890".enumerated() { m[c] = (0x1E + i, false) }
        for (i, c) in "!@#$%^&*()".enumerated() { m[c] = (0x1E + i, true) }
        let rest: [(Character, Character, Int)] = [
            ("-", "_", 0x2D), ("=", "+", 0x2E), ("[", "{", 0x2F), ("]", "}", 0x30), ("\\", "|", 0x31),
            (";", ":", 0x33), ("'", "\"", 0x34), ("`", "~", 0x35), (",", "<", 0x36), (".", ">", 0x37), ("/", "?", 0x38),
        ]
        for (plain, shifted, usage) in rest { m[plain] = (usage, false); m[shifted] = (usage, true) }
        m[" "] = (0x2C, false)
        m["\n"] = (0x28, false)
        m["\r"] = (0x28, false)
        m["\t"] = (0x2B, false)
        m["\u{8}"] = (0x2A, false) // Delete (backspace)
        return m
    }()

    /// Named keys for shortcuts.
    static let names: [String: Int] = [
        "return": 0x28, "enter": 0x28, "escape": 0x29, "esc": 0x29, "delete": 0x2A, "backspace": 0x2A, "tab": 0x2B,
        "space": 0x2C, "right": 0x4F, "left": 0x50, "down": 0x51, "up": 0x52, "home": 0x4A, "end": 0x4D,
        "pageup": 0x4B, "pagedown": 0x4E, "forwarddelete": 0x4C,
    ]

    /// Key presses for `text`. Throws, naming the characters, when some cannot be typed as keys (accents, emoji...).
    public static func strokes(for text: String) throws -> [KeyStroke] {
        var out: [KeyStroke] = []
        var missing: [Character] = []
        // "\r\n" is one Character in Swift: type it as one Return.
        for c in text {
            let key: Character = c == "\r\n" ? "\n" : c
            guard let (usage, shift) = map[key] else {
                if !missing.contains(c) { missing.append(c) }
                continue
            }
            out.append(KeyStroke(usage: usage, modifiers: shift ? [KeyModifier.shift.usage] : []))
        }
        guard missing.isEmpty else {
            let list = missing.prefix(8).map { "\"\($0)\"" }.joined(separator: ", ")
            throw HubError("Can't type \(list) as keys (only US keyboard characters can be typed). Put the text on the clipboard with set_clipboard, then paste it with press_shortcut key v and modifiers [command].")
        }
        return out
    }

    /// One shortcut: a single character, or a name like return, tab, escape, delete, up, down, left, right, space.
    public static func shortcut(key: String, modifiers: [KeyModifier]) throws -> KeyStroke {
        var mods = modifiers.map(\.usage)
        let usage: Int
        if let named = names[key.lowercased()] {
            usage = named
        } else if key.count == 1, let (u, shift) = map[Character(key)] {
            usage = u
            if shift, !mods.contains(KeyModifier.shift.usage) { mods.append(KeyModifier.shift.usage) }
        } else {
            throw HubError("Unknown key \"\(key)\". Use one character, or one of: \(names.keys.sorted().joined(separator: ", ")).")
        }
        return KeyStroke(usage: usage, modifiers: mods)
    }
}
