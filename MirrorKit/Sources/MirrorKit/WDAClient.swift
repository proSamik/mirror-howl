import Foundation

/// Hardware buttons WebDriverAgent can press on an iPad.
public enum DeviceButton: String, Sendable, CaseIterable {
    case home, volumeUp, volumeDown
}

/// Control of the iPad through the Agent Bridge (Appium WebDriverAgent). Coordinates are iPad points.
public protocol AgentBridge: Sendable {
    func status() async throws -> JSONValue
    func windowSize() async throws -> CGSizeValue
    func tap(x: Double, y: Double) async throws
    func doubleTap(x: Double, y: Double) async throws
    func longPress(x: Double, y: Double, seconds: Double) async throws
    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, seconds: Double) async throws
    func typeText(_ text: String) async throws
    func press(_ button: DeviceButton) async throws
    func launchApp(bundleId: String) async throws
    func activeApps() async throws -> JSONValue
    func source() async throws -> JSONValue
    /// The frontmost app's interface orientation, or nil if unknown.
    func orientation() async throws -> InterfaceOrientation?
    /// Bundle id of the frontmost app.
    func activeAppBundleId() async throws -> String?
    /// Brings an app to the front (launches it if needed).
    func activateApp(bundleId: String) async throws
    /// Element ids found with a WebDriver locator ("accessibility id", "predicate string", "class name"...).
    func findElements(using: String, value: String) async throws -> [String]
    /// Taps an element found with `findElements`.
    func click(elementId: String) async throws
    func getClipboard() async throws -> String
    func setClipboard(_ text: String) async throws
    func isLocked() async throws -> Bool
    /// Wakes the screen. Without a passcode it unlocks; with one it only shows the keypad.
    func unlock() async throws
    func lock() async throws
    /// Rotates the device (`POST /orientation`). Fails when the front app does not support it.
    func setOrientation(_ orientation: InterfaceOrientation) async throws
    /// Raw W3C actions (`POST /session/:id/actions`).
    func performActions(_ body: JSONValue) async throws
    /// A one-finger gesture (default: W3C actions through WebDriverAgent).
    func performTouch(_ steps: [TouchStep]) async throws
    /// "Agent Bridge" or "fast touch (CoreDevice)".
    func inputPathName() async -> String
    /// True when touches go through fast touch (real HID), so gestures can use the quick shapes.
    func hasFastTouch() async -> Bool
    /// A hardware-keyboard shortcut, e.g. "h" with [.command]. Best effort: apps may ignore it.
    func pressShortcut(key: String, modifiers: [KeyModifier]) async throws
    /// PNG of the screen taken by WebDriverAgent (`GET /screenshot`). Slower than the stream, but always current.
    func screenshot() async throws -> Data
}

extension AgentBridge {
    /// One-finger gesture from steps; WebDriverAgent runs it as W3C actions. A fast backend overrides it.
    public func performTouch(_ steps: [TouchStep]) async throws { try await performActions(SystemGestures.actionsBody(steps)) }
    /// Which path input takes, for tool replies.
    public func inputPathName() async -> String { "Agent Bridge" }
    public func hasFastTouch() async -> Bool { false }
}

/// A Sendable size (CGSize is fine too, but this keeps the protocol free of CoreGraphics).
public struct CGSizeValue: Sendable, Equatable {
    public var width: Double
    public var height: Double
    public init(width: Double, height: Double) { self.width = width; self.height = height }
}

public struct AgentBridgeError: Error, LocalizedError, Sendable, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Small HTTP client for WebDriverAgent (W3C WebDriver plus WDA's own /wda routes).
/// Routes verified against appium-webdriveragent 17.2.1 (appium/appium-ios, packages/webdriveragent).
public actor WDAClient: AgentBridge {
    public nonisolated let baseURL: URL
    private let session: URLSession
    private var sessionId: String?

    public init(baseURL: URL, timeout: TimeInterval = 30) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    /// `http://<ip>:8100`
    public static func url(host: String, port: Int = MirrorProtocol.agentBridgePort) -> URL? {
        // IPv6 needs brackets, and a zone ("%en0") must be written "%25en0" in a URL.
        let h = host.contains(":") && !host.hasPrefix("[") ? "[\(host.replacingOccurrences(of: "%", with: "%25"))]" : host
        return URL(string: "http://\(h):\(port)")
    }

    // MARK: Requests

    /// Sends one request and returns the response's `value`. Throws with WDA's message on errors.
    @discardableResult
    func request(_ method: String, _ path: String, body: JSONValue? = nil, timeout: TimeInterval? = nil) async throws -> JSONValue {
        guard let url = URL(string: path, relativeTo: baseURL) else { throw AgentBridgeError("Bad path \(path)") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let timeout { req.timeoutInterval = timeout }
        if let body {
            req.httpBody = body.encoded()
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw AgentBridgeError("Agent Bridge (WebDriverAgent) is not reachable at \(baseURL.absoluteString): \(error.localizedDescription). Start it with scripts/install-agent-bridge.sh and keep the iPad unlocked on the same Wi-Fi.")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONValue.decode(data)) ?? .null
        if let sid = json["sessionId"]?.stringValue, !sid.isEmpty, path == "/session" { sessionId = sid }
        let value = json["value"] ?? .null
        if status >= 400 || value["error"] != nil {
            let kind = value["error"]?.stringValue ?? "HTTP \(status)"
            let message = value["message"]?.stringValue ?? String(decoding: data.prefix(300), as: UTF8.self)
            throw WDAResponseError(kind: kind, message: message)
        }
        return value
    }

    struct WDAResponseError: Error, LocalizedError {
        var kind: String
        var message: String
        var errorDescription: String? { "WebDriverAgent error (\(kind)): \(message)" }
        var isInvalidSession: Bool { kind == "invalid session id" || message.lowercased().contains("session does not exist") }
    }

    /// Creates a session if there is none. WDA needs one for most gestures.
    func ensureSession() async throws -> String {
        if let sessionId { return sessionId }
        let value = try await request("POST", "/session", body: ["capabilities": ["alwaysMatch": [:], "firstMatch": [[:]]]])
        if let sid = value["sessionId"]?.stringValue ?? sessionId {
            sessionId = sid
            // Do not wait for the app to be idle or for animations: they add seconds to every tap. Free to set.
            _ = try? await request("POST", "/session/\(sid)/appium/settings",
                                   body: ["settings": ["waitForIdleTimeout": 0, "animationCoolOffTimeout": 0, "shouldWaitForQuiescence": false]])
            return sid
        }
        throw AgentBridgeError("WebDriverAgent did not return a session id.")
    }

    /// Runs a session route, recreating the session once if WDA forgot it (it restarts, the app changed...).
    @discardableResult
    func sessionRequest(_ method: String, _ route: String, body: JSONValue? = nil) async throws -> JSONValue {
        let sid = try await ensureSession()
        do {
            return try await request(method, "/session/\(sid)\(route)", body: body)
        } catch let e as WDAResponseError where e.isInvalidSession {
            sessionId = nil
            let fresh = try await ensureSession()
            return try await request(method, "/session/\(fresh)\(route)", body: body)
        }
    }

    // MARK: AgentBridge

    public func status() async throws -> JSONValue { try await request("GET", "/status", timeout: 5) }

    /// Session-free route, so a status-only client never creates a session (a new session would end the input one).
    public func windowSize() async throws -> CGSizeValue {
        let v = try await request("GET", "/window/size", timeout: 10)
        guard let w = v["width"]?.doubleValue, let h = v["height"]?.doubleValue else { throw AgentBridgeError("No window size in WebDriverAgent reply.") }
        return CGSizeValue(width: w, height: h)
    }

    public func tap(x: Double, y: Double) async throws {
        try await sessionRequest("POST", "/wda/tap", body: ["x": .double(x), "y": .double(y)])
    }

    public func doubleTap(x: Double, y: Double) async throws {
        try await sessionRequest("POST", "/wda/doubleTap", body: ["x": .double(x), "y": .double(y)])
    }

    public func longPress(x: Double, y: Double, seconds: Double) async throws {
        try await sessionRequest("POST", "/wda/touchAndHold", body: ["x": .double(x), "y": .double(y), "duration": .double(seconds)])
    }

    /// A W3C touch action: finger down at the start, move over `seconds`, finger up.
    public func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, seconds: Double) async throws {
        try await sessionRequest("POST", "/actions", body: Self.swipeActions(fromX: fromX, fromY: fromY, toX: toX, toY: toY, seconds: seconds))
    }

    static func swipeActions(fromX: Double, fromY: Double, toX: Double, toY: Double, seconds: Double) -> JSONValue {
        let ms = Int((max(0.05, seconds) * 1000).rounded())
        return ["actions": [[
            "type": "pointer", "id": "finger1", "parameters": ["pointerType": "touch"],
            "actions": [
                ["type": "pointerMove", "duration": 0, "x": .double(fromX), "y": .double(fromY)],
                ["type": "pointerDown", "button": 0],
                ["type": "pause", "duration": 50],
                ["type": "pointerMove", "duration": .int(ms), "x": .double(toX), "y": .double(toY)],
                ["type": "pointerUp", "button": 0],
            ],
        ]]]
    }

    /// Types into the focused field. "\n" is Return, "\u{8}" is Delete.
    public func typeText(_ text: String) async throws {
        try await sessionRequest("POST", "/wda/keys", body: ["value": [.string(text)]])
    }

    public func press(_ button: DeviceButton) async throws {
        if button == .home {
            try await request("POST", "/wda/homescreen", body: [:])
        } else {
            try await sessionRequest("POST", "/wda/pressButton", body: ["name": .string(button.rawValue)])
        }
    }

    /// Brings the app to the front (launches it if needed).
    public func launchApp(bundleId: String) async throws {
        try await sessionRequest("POST", "/wda/apps/launch", body: ["bundleId": .string(bundleId)])
    }

    /// Apps that are running in the foreground or background (WDA cannot list every installed app).
    public func activeApps() async throws -> JSONValue { try await sessionRequest("GET", "/wda/apps/list") }

    public func orientation() async throws -> InterfaceOrientation? {
        try await request("GET", "/orientation", timeout: 10).stringValue.flatMap(InterfaceOrientation.init(wdaValue:))
    }

    public func activeAppBundleId() async throws -> String? {
        try await request("GET", "/wda/activeAppInfo", timeout: 10)["bundleId"]?.stringValue
    }

    public func activateApp(bundleId: String) async throws {
        try await sessionRequest("POST", "/wda/apps/activate", body: ["bundleId": .string(bundleId)])
    }

    public func findElements(using: String, value: String) async throws -> [String] {
        let v = try await sessionRequest("POST", "/elements", body: ["using": .string(using), "value": .string(value)])
        return (v.arrayValue ?? []).compactMap { $0["ELEMENT"]?.stringValue ?? $0["element-6066-11e4-a07c-4f3d5f6b7a28"]?.stringValue }
    }

    public func click(elementId: String) async throws {
        try await sessionRequest("POST", "/element/\(elementId)/click", body: [:])
    }

    /// Plain text on the iPad's clipboard (WDA sends it base64 encoded).
    public func getClipboard() async throws -> String {
        try await withRunnerInFront {
            let v = try await self.request("POST", "/wda/getPasteboard", body: ["contentType": "plaintext"])
            guard let b64 = v.stringValue, let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else { return "" }
            return String(decoding: data, as: UTF8.self)
        }
    }

    public func setClipboard(_ text: String) async throws {
        try await withRunnerInFront {
            try await self.request("POST", "/wda/setPasteboard", body: ["contentType": "plaintext", "content": .string(Data(text.utf8).base64EncodedString())])
        }
    }

    // MARK: Clipboard access

    private var runnerBundleIdCache: String?

    /// The WebDriverAgent runner app's bundle ID, e.g. `<prefix>.WebDriverAgentRunner.xctrunner`.
    /// `/status` reports it when the bridge was started with WDA_PRODUCT_BUNDLE_IDENTIFIER (install-agent-bridge.sh does);
    /// otherwise it guesses from this Mac app's own bundle ID prefix.
    func runnerBundleId() async -> String? {
        if let runnerBundleIdCache { return runnerBundleIdCache }
        var base: String?
        if let reported = try? await status()["build"]?["productBundleIdentifier"]?.stringValue,
           !reported.hasPrefix("com.facebook.") { base = reported }
        if base == nil, let own = Bundle.main.bundleIdentifier, let dot = own.lastIndex(of: ".") {
            base = own[..<dot] + ".WebDriverAgentRunner"
        }
        let id = base.map { $0.hasSuffix(".xctrunner") ? $0 : $0 + ".xctrunner" }
        runnerBundleIdCache = id
        return id
    }

    /// iOS hides the clipboard from apps in the background, and the WDA runner normally is in the background.
    /// Brings the runner to the front for the call, then returns to the app that was in front.
    func withRunnerInFront<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        guard let runner = await runnerBundleId() else { return try await body() }
        let previous = try? await activeAppBundleId()
        do { try await activateApp(bundleId: runner) } catch {
            runnerBundleIdCache = nil
            return try await body()   // Unknown runner ID: try from the background.
        }
        let result: Result<T, Error>
        do { result = .success(try await body()) } catch { result = .failure(error) }
        if let previous, previous != runner {
            if previous == "com.apple.springboard" { try? await press(.home) }
            else { try? await activateApp(bundleId: previous) }
        }
        return try result.get()
    }

    public func isLocked() async throws -> Bool {
        try await request("GET", "/wda/locked", timeout: 5).boolValue ?? false
    }

    public func screenshot() async throws -> Data {
        let v = try await request("GET", "/screenshot", timeout: 20)
        guard let b64 = v.stringValue, let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !data.isEmpty else {
            throw AgentBridgeError("WebDriverAgent returned no screenshot.")
        }
        return data
    }

    public func lock() async throws {
        try await request("POST", "/wda/lock", body: [:], timeout: 15)
    }

    public func setOrientation(_ orientation: InterfaceOrientation) async throws {
        try await sessionRequest("POST", "/orientation", body: ["orientation": .string(orientation.wdaValue)])
    }

    public func performActions(_ body: JSONValue) async throws {
        try await sessionRequest("POST", "/actions", body: body)
    }

    /// `POST /session/:id/wda/element/0/keyboardInput` (element 0 = the active app), WDA 17.2.1, iPadOS 17+.
    public func pressShortcut(key: String, modifiers: [KeyModifier]) async throws {
        try await sessionRequest("POST", "/wda/element/0/keyboardInput",
                                 body: ["keys": [["key": .string(key), "modifierFlags": .int(KeyModifier.flags(modifiers))]]])
    }

    public func unlock() async throws {
        try await request("POST", "/wda/unlock", body: [:], timeout: 15)
    }

    /// WebDriver "predicate string" matching a label, name or value exactly, optionally of one element type.
    public static func predicate(text: String, type: String?) -> String {
        let quoted = "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
        var p = "(label == \(quoted) OR name == \(quoted) OR value == \(quoted))"
        if let type, !type.isEmpty {
            let t = type.hasPrefix("XCUIElementType") ? type : "XCUIElementType" + type
            p += " AND type == '\(t)'"
        }
        return p
    }

    /// The accessibility tree of the frontmost app as JSON.
    public func source() async throws -> JSONValue {
        let sid = try await ensureSession()
        return try await request("GET", "/session/\(sid)/source?format=json", timeout: 60)
    }
}
