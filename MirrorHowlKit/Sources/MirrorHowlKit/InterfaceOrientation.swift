import Foundation

/// How the front app's interface is turned (UIInterfaceOrientation). SpringBoard reports it; touches, the camera dot,
/// the cutout and the window shape follow it.
///
/// UIKit names landscape by where the Home button would be, the device by where its top is, so they are crossed:
/// interface landscapeRight is device landscapeLeft (the device turned counter-clockwise, its right edge up).
public enum InterfaceOrientation: String, Sendable, Equatable, CaseIterable {
    case portrait, portraitUpsideDown, landscapeLeft, landscapeRight

    public var isLandscape: Bool { self == .landscapeLeft || self == .landscapeRight }

    /// SpringBoard's `getInterfaceOrientation` value (UIInterfaceOrientation raw values).
    public init?(springBoard value: Int) {
        switch value {
        case 1: self = .portrait
        case 2: self = .portraitUpsideDown
        case 3: self = .landscapeRight
        case 4: self = .landscapeLeft
        default: return nil
        }
    }

    /// The interface a device orientation gives (CoreDevice names: "portrait", "landscapeLeft"...), when the app turns.
    public init?(deviceOrientation name: String) {
        switch name {
        case "portrait": self = .portrait
        case "portraitUpsideDown": self = .portraitUpsideDown
        case "landscapeLeft": self = .landscapeRight
        case "landscapeRight": self = .landscapeLeft
        default: return nil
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

/// One 90 degree turn of the device through CoreDevice's devicecontrol service: left is counter-clockwise.
public enum RotationStep: String, Sendable, Equatable {
    case left, right
}

/// The device's own orientation as CoreDevice reports it, in interface terms, and whether Rotation Lock is on.
public struct DeviceOrientationState: Sendable, Equatable {
    /// The interface this device orientation gives; nil when unknown (face up with no earlier orientation).
    public var orientation: InterfaceOrientation?
    public var rotationLocked: Bool
    public init(orientation: InterfaceOrientation?, rotationLocked: Bool) {
        self.orientation = orientation
        self.rotationLocked = rotationLocked
    }
}

/// Rotating the device, and what to tell the user when the screen did not turn.
public enum Rotation {
    public enum Outcome: Equatable, Sendable {
        case rotated(InterfaceOrientation)
        /// Already like that.
        case unchanged(InterfaceOrientation)
        /// The device turned but the front app stayed: it does not support that orientation.
        case appDoesNotRotate
        /// The device turned but nothing on screen did: Rotation Lock is on.
        case rotationLocked
        /// The device kept its own orientation: it ignored the turn. The iPhone (iOS 27.2) does this every time, even
        /// for Xcode's `devicectl device orientation set`, while the iPad takes it.
        case deviceDidNotTurn

        public var message: String { message(device: "device") }

        /// What to tell the user; `device` is "iPhone", "iPad"...
        public func message(device: String) -> String {
            switch self {
            case .rotated(let o): return "Rotated to \(o.title.lowercased())."
            case .unchanged(let o): return "Already in \(o.title.lowercased())."
            case .appDoesNotRotate: return "This app doesn't rotate."
            case .rotationLocked: return "Turn off Rotation Lock in Control Center."
            case .deviceDidNotTurn: return "The \(device) ignored the turn from the Mac. Turn it by hand."
            }
        }
    }

    /// The other shape: portrait goes to landscape and back.
    public static func toggled(_ o: InterfaceOrientation?) -> InterfaceOrientation {
        (o?.isLandscape ?? false) ? .portrait : .landscapeRight
    }

    /// Interface orientations in the order one `left` step moves the device through (portrait, device landscapeLeft,
    /// upside down, device landscapeRight), measured with devicecontrol.
    static let leftCycle: [InterfaceOrientation] = [.portrait, .landscapeRight, .portraitUpsideDown, .landscapeLeft]

    /// The fewest 90 degree steps from one orientation to another.
    public static func steps(from: InterfaceOrientation, to: InterfaceOrientation) -> [RotationStep] {
        guard let a = leftCycle.firstIndex(of: from), let b = leftCycle.firstIndex(of: to) else { return [] }
        switch (b - a + 4) % 4 {
        case 1: return [.left]
        case 2: return [.left, .left]
        case 3: return [.right]
        default: return []
        }
    }

    /// Turns the device until the interface shows `target` (nil flips portrait and landscape). When the screen does
    /// not follow, the device is turned back, so its orientation matches the screen again.
    public static func rotate(to target: InterfaceOrientation?, services: any DeviceServices,
                              settle: Duration = .milliseconds(900)) async throws -> Outcome {
        let before = try await services.interfaceOrientation()
        let wanted = target ?? toggled(before)
        if before == wanted { return .unchanged(wanted) }
        let device = try await services.deviceOrientation()
        let start = device.orientation ?? before
        var turned = device
        for step in steps(from: start, to: wanted) { turned = try await services.rotate(step) }
        // Each answer says how the device is turned now. Still the same: it ignored the turn, so nothing on screen
        // can follow, whatever the app or Rotation Lock (the iPhone does this). Nothing to turn back either.
        if let now = turned.orientation, now == start, device.orientation != nil {
            return (try? await services.interfaceOrientation()) == wanted ? .rotated(wanted) : .deviceDidNotTurn
        }
        try? await Task.sleep(for: settle)
        if (try? await services.interfaceOrientation()) == wanted { return .rotated(wanted) }
        for step in steps(from: wanted, to: start) { _ = try? await services.rotate(step) }
        return device.rotationLocked ? .rotationLocked : .appDoesNotRotate
    }
}
