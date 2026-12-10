import Foundation

/// Which toolbar buttons fit in the window's strip; the rest go into the "…" menu (always shown at the far right).
public enum StripLayout {
    public enum Item: String, CaseIterable, Sendable {
        case home, back, appSwitcher, spotlight, screenCamera, screenshot, rotate

        /// Width in points (icons 28, the Screen/Camera capsule 50).
        public var width: Double { self == .screenCamera ? 50 : 28 }
    }

    /// Priority order: the first ones stay longest.
    public static let priority: [Item] = [.home, .appSwitcher, .spotlight, .screenCamera, .screenshot, .rotate]
    /// Order on screen when they fit.
    public static let displayOrder: [Item] = [.home, .appSwitcher, .spotlight, .rotate, .screenshot, .screenCamera]
    /// Android: Back instead of Spotlight, no Rotate (the phone turns itself).
    public static let androidPriority: [Item] = [.home, .back, .appSwitcher, .screenCamera, .screenshot]
    public static let androidOrder: [Item] = [.back, .home, .appSwitcher, .screenshot, .screenCamera]

    public static let spacing = 6.0
    /// Window buttons on the left (about 70 pt) plus a little margin.
    public static let trafficLights = 78.0
    public static let padding = 8.0
    public static let moreButton = 28.0

    /// Buttons shown in the strip for a window this wide, in display order; everything else goes to "…".
    public static func visible(windowWidth: Double, android: Bool = false) -> (shown: [Item], overflow: [Item]) {
        let priority = android ? androidPriority : priority, displayOrder = android ? androidOrder : displayOrder
        var available = windowWidth - trafficLights - 2 * padding - moreButton - spacing
        var shown: Set<Item> = []
        for item in priority {
            let need = item.width + spacing
            guard available >= need else { break } // strict priority: nothing lower jumps ahead
            available -= need
            shown.insert(item)
        }
        return (displayOrder.filter { shown.contains($0) }, priority.filter { !shown.contains($0) })
    }
}
