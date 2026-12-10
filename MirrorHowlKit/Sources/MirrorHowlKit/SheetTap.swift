import Foundation

/// The system sharing sheet's frame, as the device app sees it (screen points, as the screen is held now).
public struct SheetFrame: Codable, Sendable, Equatable {
    public var x: Double, y: Double, width: Double, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
}

/// Where the sheet's Start button is inside the sheet, learned once per device model and orientation from the tap
/// that started sharing (found by reading the screen). Later starts tap it as soon as the sheet is up: reading the
/// screen takes seconds on an iPhone, where there is no stream yet and a CoreDevice screenshot is a big PNG.
public struct SheetTap: Codable, Sendable, Equatable {
    /// The button's centre as a fraction of the sheet's width and height.
    public var fx: Double, fy: Double

    public init(fx: Double, fy: Double) { self.fx = fx; self.fy = fy }

    /// nil when the tap was outside the sheet (then it was not the sheet's button).
    public init?(tapX: Double, tapY: Double, sheet: SheetFrame) {
        guard sheet.width > 0, sheet.height > 0 else { return nil }
        let fx = (tapX - sheet.x) / sheet.width, fy = (tapY - sheet.y) / sheet.height
        guard (0...1).contains(fx), (0...1).contains(fy) else { return nil }
        self.init(fx: fx, fy: fy)
    }

    public func point(in sheet: SheetFrame) -> (x: Double, y: Double) {
        (sheet.x + fx * sheet.width, sheet.y + fy * sheet.height)
    }

    /// The key it is remembered under: "iPhone17,3 portrait".
    public static func key(model: String, landscape: Bool) -> String { "\(model) \(landscape ? "landscape" : "portrait")" }
}
