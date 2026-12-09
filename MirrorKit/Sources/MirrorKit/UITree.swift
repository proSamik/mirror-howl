import Foundation

/// Turns WebDriverAgent's JSON page source into a short, readable list for agents.
///
/// Only elements that are visible and carry a label, name, value or a useful type are kept. Each line has the
/// element type, its text, its frame and its centre in iPad points, ready to pass to `tap`.
public enum UITreeTrimmer {
    /// Types worth listing even without text.
    static let interactiveTypes: Set<String> = [
        "Button", "TextField", "SecureTextField", "SearchField", "TextView", "Switch", "Slider", "Cell", "Link",
        "Key", "Icon", "Tab", "SegmentedControl", "Stepper", "PickerWheel", "Toggle", "MenuItem", "Image",
    ]

    public struct Element: Sendable, Equatable {
        public var type: String
        public var text: String
        public var x: Double, y: Double, width: Double, height: Double
        public var enabled: Bool
        public var depth: Int
        /// label, name and value, each trimmed (for searching).
        public var texts: [String] = []
        /// The frame was reported in portrait points and converted (system UI in landscape).
        public var convertedFromPortrait = false
        public var centerX: Double { x + width / 2 }
        public var centerY: Double { y + height / 2 }
    }

    public static func elements(from source: JSONValue) -> [Element] {
        var out: [Element] = []
        walk(source, depth: 0, into: &out)
        return out
    }

    /// The text form agents read. `maxElements` keeps responses small.
    public static func render(_ source: JSONValue, maxElements: Int = 400) -> String {
        let all = elements(from: source)
        guard !all.isEmpty else { return "No visible elements found. Take a screenshot to see the screen." }
        var lines = ["\(all.count) visible elements. Format: Type \"text\" frame=(x,y,w,h) center=(x,y), in iPad points."]
        for e in all.prefix(maxElements) {
            let indent = String(repeating: "  ", count: min(e.depth, 12))
            var line = "\(indent)\(e.type)"
            if !e.text.isEmpty { line += " \"\(e.text)\"" }
            line += " frame=(\(fmt(e.x)),\(fmt(e.y)),\(fmt(e.width)),\(fmt(e.height))) center=(\(fmt(e.centerX)),\(fmt(e.centerY)))"
            if !e.enabled { line += " disabled" }
            lines.append(line)
        }
        if all.count > maxElements { lines.append("... \(all.count - maxElements) more elements not shown.") }
        return lines.joined(separator: "\n")
    }

    /// Elements whose label, name or value matches `text`: exact matches (ignoring case) first, then partial ones.
    /// `type` is an element type like "Button" (the "XCUIElementType" prefix is optional).
    public static func find(_ text: String, type: String? = nil, in elements: [Element]) -> [Element] {
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wantedType = type.map { $0.hasPrefix("XCUIElementType") ? String($0.dropFirst("XCUIElementType".count)) : $0 }?.lowercased()
        let candidates = elements.filter { wantedType == nil || $0.type.lowercased() == wantedType }
        let exact = candidates.filter { $0.texts.contains { $0.lowercased() == wanted } }
        if !exact.isEmpty { return exact }
        return candidates.filter { $0.texts.contains { $0.lowercased().contains(wanted) } }
    }

    private static func fmt(_ v: Double) -> String {
        v.rounded() == v ? String(Int(v)) : String(format: "%.1f", v)
    }

    private static func walk(_ node: JSONValue, depth: Int, into out: inout [Element]) {
        guard let o = node.objectValue else { return }
        let rawType = o["type"]?.stringValue ?? "Other"
        let type = rawType.hasPrefix("XCUIElementType") ? String(rawType.dropFirst("XCUIElementType".count)) : rawType
        let visible = o["isVisible"]?.boolValue ?? o["visible"]?.boolValue ?? true
        let enabled = o["isEnabled"]?.boolValue ?? o["enabled"]?.boolValue ?? true
        let rect = o["rect"]
        let x = rect?["x"]?.doubleValue ?? 0, y = rect?["y"]?.doubleValue ?? 0
        let w = rect?["width"]?.doubleValue ?? 0, h = rect?["height"]?.doubleValue ?? 0

        var parts: [String] = []
        for key in ["label", "name", "value"] {
            if let s = o[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty, !parts.contains(s) {
                parts.append(s)
            }
        }
        var text = parts.joined(separator: " | ")
        if text.count > 120 { text = String(text.prefix(117)) + "..." }

        let keep = visible && w > 0 && h > 0 && (!text.isEmpty || interactiveTypes.contains(type))
            && !["Application", "Window"].contains(type)
        if keep {
            out.append(Element(type: type, text: text, x: x, y: y, width: w, height: h, enabled: enabled, depth: depth, texts: parts,
                               convertedFromPortrait: o["portraitFixed"]?.boolValue ?? false))
        }
        for child in o["children"]?.arrayValue ?? [] {
            walk(child, depth: keep ? depth + 1 : depth, into: &out)
        }
    }
}

/// The interface orientation WebDriverAgent reports with `GET /orientation`.
///
/// WebDriverAgent compares the app's UIInterfaceOrientation with UIDeviceOrientation numbers, so its names are
/// swapped for landscape: "LANDSCAPE" means UIInterfaceOrientationLandscapeRight (raw value 3) and
/// "UIA_DEVICE_ORIENTATION_LANDSCAPERIGHT" means UIInterfaceOrientationLandscapeLeft (raw value 4).
public enum InterfaceOrientation: String, Sendable, Equatable, CaseIterable {
    case portrait, portraitUpsideDown, landscapeLeft, landscapeRight

    public init?(wdaValue: String) {
        switch wdaValue.uppercased() {
        case "PORTRAIT": self = .portrait
        case "UIA_DEVICE_ORIENTATION_PORTRAIT_UPSIDEDOWN", "PORTRAIT_UPSIDEDOWN": self = .portraitUpsideDown
        case "LANDSCAPE": self = .landscapeRight
        case "UIA_DEVICE_ORIENTATION_LANDSCAPERIGHT": self = .landscapeLeft
        default: return nil
        }
    }

    public var isLandscape: Bool { self == .landscapeLeft || self == .landscapeRight }

    /// The value for WebDriverAgent's `POST /orientation` (the same names `GET /orientation` returns).
    public var wdaValue: String {
        switch self {
        case .portrait: return "PORTRAIT"
        case .portraitUpsideDown: return "UIA_DEVICE_ORIENTATION_PORTRAIT_UPSIDEDOWN"
        case .landscapeRight: return "LANDSCAPE"
        case .landscapeLeft: return "UIA_DEVICE_ORIENTATION_LANDSCAPERIGHT"
        }
    }

    /// Names used by MCP tools and menus.
    public var toolName: String {
        switch self {
        case .portrait: return "portrait"
        case .portraitUpsideDown: return "portrait_upside_down"
        case .landscapeLeft: return "landscape_left"
        case .landscapeRight: return "landscape_right"
        }
    }

    public init?(toolName: String) {
        guard let o = Self.allCases.first(where: { $0.toolName == toolName.lowercased() }) else { return nil }
        self = o
    }

    public var title: String {
        switch self {
        case .portrait: return "Portrait"
        case .portraitUpsideDown: return "Portrait Upside Down"
        case .landscapeLeft: return "Landscape Left"
        case .landscapeRight: return "Landscape Right"
        }
    }
}

/// Rotating the device through the Agent Bridge, and what to tell the user when it did not turn.
public enum Rotation {
    public enum Outcome: Equatable, Sendable {
        case rotated(InterfaceOrientation)
        /// Already like that.
        case unchanged(InterfaceOrientation)
        /// The front app does not support that orientation (WebDriverAgent refused).
        case appDoesNotRotate
        /// The call worked but nothing turned: most likely Rotation Lock.
        case rotationLocked

        public var message: String {
            switch self {
            case .rotated(let o): return "Rotated to \(o.title.lowercased())."
            case .unchanged(let o): return "Already in \(o.title.lowercased())."
            case .appDoesNotRotate: return "This app doesn't rotate."
            case .rotationLocked: return "Turn off Rotation Lock in Control Center."
            }
        }
    }

    /// The other shape: portrait goes to landscape and back.
    public static func toggled(_ o: InterfaceOrientation?) -> InterfaceOrientation {
        (o?.isLandscape ?? false) ? .portrait : .landscapeRight
    }

    public static func rotate(to target: InterfaceOrientation?, bridge: any AgentBridge, settle: Duration = .milliseconds(900)) async throws -> Outcome {
        let before = try? await bridge.orientation()
        let wanted = target ?? toggled(before ?? nil)
        if before == wanted { return .unchanged(wanted) }
        do {
            try await bridge.setOrientation(wanted)
        } catch {
            return .appDoesNotRotate
        }
        try? await Task.sleep(for: settle)
        let after = (try? await bridge.orientation()) ?? nil
        if after == wanted { return .rotated(wanted) }
        return after == before ? .rotationLocked : .appDoesNotRotate
    }
}

/// Fixes system UI frames in landscape.
///
/// In landscape, WebDriverAgent reports the app's own elements in landscape points, but SpringBoard and system UI
/// (alerts, the "Start Sharing" sheet) in portrait points. Seen on an iPad in landscape (1408 x 970 pt, so the
/// portrait width is 970): an alert button reported at (441, 704) is really at (704, 529).
/// This finds subtrees that are in portrait points and converts their frames, so every reported frame can be tapped.
public enum SystemUIFix {
    /// Converts a portrait point to the current landscape orientation.
    /// `portrait` is the screen size held upright (width < height).
    public static func landscapePoint(x: Double, y: Double, portrait: CGSizeValue, orientation: InterfaceOrientation) -> (x: Double, y: Double) {
        switch orientation {
        case .landscapeRight: return (y, portrait.width - x) // observed on device: x = y_port, y = W_port - x_port
        case .landscapeLeft: return (portrait.height - y, x)
        default: return (x, y)
        }
    }

    static func landscapeRect(_ r: (x: Double, y: Double, w: Double, h: Double), portrait: CGSizeValue, orientation: InterfaceOrientation) -> (x: Double, y: Double, w: Double, h: Double) {
        switch orientation {
        case .landscapeRight: return (r.y, portrait.width - r.x - r.w, r.h, r.w)
        case .landscapeLeft: return (portrait.height - r.y - r.h, r.x, r.h, r.w)
        default: return r
        }
    }

    /// Returns the tree with portrait-point subtrees converted, and how many elements were converted.
    /// `screen` is the screen size in the current orientation (WebDriverAgent window size).
    public static func normalize(_ source: JSONValue, orientation: InterfaceOrientation?, screen: CGSizeValue) -> (tree: JSONValue, converted: Int) {
        let landscape = orientation?.isLandscape ?? (screen.width > screen.height)
        guard landscape, screen.width > screen.height else { return (source, 0) }
        // If WebDriverAgent did not say which landscape, use the direction seen on the device.
        let o = orientation?.isLandscape == true ? orientation! : .landscapeRight
        let portrait = CGSizeValue(width: screen.height, height: screen.width)
        var count = 0
        let tree = walk(source, inPortrait: false, portrait: portrait, orientation: o, count: &count)
        return (tree, count)
    }

    private static func rect(of node: [String: JSONValue]) -> (x: Double, y: Double, w: Double, h: Double)? {
        guard let r = node["rect"], let w = r["width"]?.doubleValue, let h = r["height"]?.doubleValue else { return nil }
        return (r["x"]?.doubleValue ?? 0, r["y"]?.doubleValue ?? 0, w, h)
    }

    /// A node whose frame is in portrait points: a full-screen root or window that is taller than wide,
    /// or an alert or sheet that is taller than wide, while the screen is landscape.
    static func isPortraitFrame(_ node: [String: JSONValue], portrait: CGSizeValue) -> Bool {
        guard let r = rect(of: node), r.w > 0, r.h > r.w else { return false }
        let rawType = node["type"]?.stringValue ?? ""
        let type = rawType.hasPrefix("XCUIElementType") ? String(rawType.dropFirst("XCUIElementType".count)) : rawType
        let fitsPortrait = r.x >= -1 && r.y >= -1 && r.x + r.w <= portrait.width + 1 && r.y + r.h <= portrait.height + 1
        switch type {
        case "Application", "Window":
            return abs(r.w - portrait.width) <= 2 && abs(r.h - portrait.height) <= 2
        case "Alert", "Sheet":
            return fitsPortrait
        default:
            return false
        }
    }

    private static func walk(_ node: JSONValue, inPortrait: Bool, portrait: CGSizeValue, orientation: InterfaceOrientation, count: inout Int) -> JSONValue {
        guard var o = node.objectValue else { return node }
        let portraitHere = inPortrait || isPortraitFrame(o, portrait: portrait)
        if portraitHere, let r = rect(of: o) {
            let n = landscapeRect(r, portrait: portrait, orientation: orientation)
            o["rect"] = ["x": .double(n.x), "y": .double(n.y), "width": .double(n.w), "height": .double(n.h)]
            o["frame"] = nil
            o["portraitFixed"] = true
            count += 1
        }
        if let children = o["children"]?.arrayValue {
            o["children"] = .array(children.map { walk($0, inPortrait: portraitHere, portrait: portrait, orientation: orientation, count: &count) })
        }
        return .object(o)
    }
}
