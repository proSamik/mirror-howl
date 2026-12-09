import Foundation

/// How touches, keys and buttons reach the device. Chosen per device.
///
/// Today: WebDriverAgent (XCTest event synthesis; about 1.2 to 1.5 s per action on the test iPad).
/// Later: iOS 27's CoreDevice developer HID services (remote.hid.digitizer, remote.hid.button, remote.hid.keyboard,
/// remote.hid.scroll, remote.universalhid) over the RemotePairing tunnel, which Xcode's Device Hub uses. Only this
/// protocol's implementation changes; the mirror window and the MCP tools call it the same way.
public protocol InputBackend: Sendable {
    /// For logs and the Debug overlay ("WebDriverAgent", "CoreDevice HID").
    var backendName: String { get }
    func tap(x: Double, y: Double) async throws
    func doubleTap(x: Double, y: Double) async throws
    func longPress(x: Double, y: Double, seconds: Double) async throws
    /// One finger from a point to another over `seconds`, as a single request.
    func drag(fromX: Double, fromY: Double, toX: Double, toY: Double, seconds: Double) async throws
    /// Scroll by a distance in points at a point (a backend without real scrolling drags).
    func scroll(atX x: Double, y: Double, dx: Double, dy: Double) async throws
    func typeText(_ text: String) async throws
    func press(_ button: DeviceButton) async throws
    func pressShortcut(key: String, modifiers: [KeyModifier]) async throws
}

extension InputBackend {
    /// Scrolling as a short drag the other way (content follows the finger).
    public func scrollByDragging(atX x: Double, y: Double, dx: Double, dy: Double) async throws {
        try await drag(fromX: x, fromY: y, toX: x - dx, toY: y - dy, seconds: 0.25)
    }
}

extension WDAClient: InputBackend {
    public nonisolated var backendName: String { "WebDriverAgent" }

    public func drag(fromX: Double, fromY: Double, toX: Double, toY: Double, seconds: Double) async throws {
        try await swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, seconds: seconds)
    }

    public func scroll(atX x: Double, y: Double, dx: Double, dy: Double) async throws {
        try await scrollByDragging(atX: x, y: y, dx: dx, dy: dy)
    }
}
