import Foundation

/// Which toolbar buttons fit in the window's strip; the rest go into the "…" menu (always shown at the far right).
public enum StripLayout {
    public enum Item: String, CaseIterable, Sendable {
        case home, back, appSwitcher, spotlight, screenCamera, screenshot, record, sound, rotate

        /// Width in points (icons 28, the Screen/Camera capsule 50, Record with its timer 72 while recording).
        public func width(recording: Bool = false) -> Double {
            switch self {
            case .screenCamera: 50
            case .record: recording ? 72 : 28
            default: 28
            }
        }
        public var width: Double { width() }
    }

    /// Priority order: the first ones stay longest. Rotate comes before Record and Sound so an iPhone window at real
    /// size (about 400 pt) still shows it; Sound then moves into "…" (its items are there too).
    public static let priority: [Item] = [.home, .appSwitcher, .spotlight, .screenCamera, .screenshot, .rotate, .record, .sound]
    /// Order on screen when they fit.
    public static let displayOrder: [Item] = [.home, .appSwitcher, .spotlight, .rotate, .screenshot, .record, .sound, .screenCamera]
    /// Android: Back instead of Spotlight.
    public static let androidPriority: [Item] = [.home, .back, .appSwitcher, .screenCamera, .screenshot, .rotate, .record, .sound]
    public static let androidOrder: [Item] = [.back, .home, .appSwitcher, .rotate, .screenshot, .record, .sound, .screenCamera]

    public static let spacing = 6.0
    /// Window buttons on the left (about 70 pt) plus a little margin.
    public static let trafficLights = 78.0
    public static let padding = 8.0
    public static let moreButton = 28.0

    /// Buttons shown in the strip for a window this wide, in display order; everything else goes to "…". While
    /// `recording`, Record (with its timer) comes first, so stopping is always one click away.
    public static func visible(windowWidth: Double, android: Bool = false, recording: Bool = false) -> (shown: [Item], overflow: [Item]) {
        var priority = android ? androidPriority : priority
        let displayOrder = android ? androidOrder : displayOrder
        if recording { priority.removeAll { $0 == .record }; priority.insert(.record, at: 0) }
        var available = windowWidth - trafficLights - 2 * padding - moreButton - spacing
        var shown: Set<Item> = []
        for item in priority {
            let need = item.width(recording: recording) + spacing
            guard available >= need else { break } // strict priority: nothing lower jumps ahead
            available -= need
            shown.insert(item)
        }
        return (displayOrder.filter { shown.contains($0) }, priority.filter { !shown.contains($0) })
    }
}
