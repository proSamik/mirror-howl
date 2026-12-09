import Foundation
import Testing
@testable import MirrorKit

/// A hub with nothing connected, like the Mac app right after launch.
struct EmptyHub: DeviceHub {
    func listDevices() async -> [DeviceSummary] { [] }
    func screenshot(deviceId: String?, maxWidth: Int?) async throws -> Screenshot { throw HubError.noDevice }
    func cameraFrame(deviceId: String?, maxWidth: Int?) async throws -> Data { throw HubError.noDevice }
    func agentBridge(deviceId: String?) async throws -> any AgentBridge { throw HubError.noDevice }
    func startScreenShare(deviceId: String?) async throws -> String { throw HubError.noDevice }
    func stopScreenShare(deviceId: String?) async throws -> String { throw HubError.noDevice }
    func setCamera(deviceId: String?, on: Bool, position: CameraPosition?) async throws -> String { throw HubError.noDevice }
    func sendFile(deviceId: String?, path: String?, name: String?, data: Data?) async throws -> String { throw HubError.noDevice }
    func receivedFiles() async -> [ReceivedFileInfo] { [] }
    func cameraCapabilities(deviceId: String?) async throws -> CameraCapabilities { CameraCapabilities(on: true, lenses: [.front], lens: .front) }
    func setCameraSettings(deviceId: String?, settings: CameraSettings) async throws -> CameraCapabilities {
        CameraCapabilities(on: true, lenses: [.front], lens: .front, zoom: settings.zoom ?? 1, error: settings.cinematic == true ? "Cinematic video is not available on this camera." : nil)
    }
}

actor RecordingBridge: AgentBridge {
    var calls: [String] = []
    var tree: JSONValue?
    var window = CGSizeValue(width: 1032, height: 1376)
    var wdaOrientation: InterfaceOrientation? = .portrait
    var locked = false
    var activeApp: String? = "com.example.notes"
    /// Predicate or id -> element ids that findElements returns.
    var findResults: [String: [String]] = [:]
    /// Runs after each call, to script a device that reacts.
    var onCall: (@Sendable (String, RecordingBridge) async -> Void)?

    func set(tree: JSONValue?) { self.tree = tree }
    func set(window: CGSizeValue, orientation: InterfaceOrientation?) { self.window = window; self.wdaOrientation = orientation }
    func set(locked: Bool) { self.locked = locked }
    func set(find key: String, ids: [String]) { findResults[key] = ids }
    func set(onCall: @escaping @Sendable (String, RecordingBridge) async -> Void) { self.onCall = onCall }
    private func log(_ c: String) async { calls.append(c); await onCall?(c, self) }

    func orientation() async throws -> InterfaceOrientation? { wdaOrientation }
    func activeAppBundleId() async throws -> String? { activeApp }
    func activateApp(bundleId: String) async throws { activeApp = bundleId; await log("activate \(bundleId)") }
    func findElements(using: String, value: String) async throws -> [String] { findResults[value] ?? [] }
    func click(elementId: String) async throws { await log("click \(elementId)") }
    func getClipboard() async throws -> String { "ipad text" }
    func setClipboard(_ text: String) async throws { await log("clipboard \(text)") }
    func isLocked() async throws -> Bool { locked }
    func unlock() async throws { await log("unlock") }
    func lock() async throws { await log("lock") }
    func performActions(_ body: JSONValue) async throws { await log("actions \(body.encodedString())") }
    func pressShortcut(key: String, modifiers: [KeyModifier]) async throws { await log("shortcut \(key) \(KeyModifier.flags(modifiers))") }
    var rotationAllowed = true
    func set(rotationAllowed: Bool) { self.rotationAllowed = rotationAllowed }
    func setOrientation(_ orientation: InterfaceOrientation) async throws {
        await log("orientation \(orientation.wdaValue)")
        guard rotationAllowed else { throw AgentBridgeError("Unable To Rotate Device") }
        wdaOrientation = orientation
    }
    var activeAppOverride: String?
    func screenshot() async throws -> Data { Data([0x89, 0x50, 0x4E, 0x47]) }
    func set(active: String?) { activeApp = active }
    func status() async throws -> JSONValue { ["ready": true] }
    func windowSize() async throws -> CGSizeValue { window }
    func tap(x: Double, y: Double) async throws { await log("tap \(x) \(y)") }
    func doubleTap(x: Double, y: Double) async throws { calls.append("doubleTap \(x) \(y)") }
    func longPress(x: Double, y: Double, seconds: Double) async throws { calls.append("longPress \(x) \(y) \(seconds)") }
    func swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, seconds: Double) async throws { calls.append("swipe \(fromX) \(fromY) \(toX) \(toY) \(seconds)") }
    func typeText(_ text: String) async throws { calls.append("type \(text)") }
    func press(_ button: DeviceButton) async throws { calls.append("press \(button.rawValue)") }
    func launchApp(bundleId: String) async throws { calls.append("launch \(bundleId)") }
    func activeApps() async throws -> JSONValue { [["bundleId": "com.apple.springboard", "pid": 1]] }
    func source() async throws -> JSONValue {
        if let tree { return tree }
        return ["type": "Application", "rect": ["x": 0, "y": 0, "width": 100, "height": 100], "children": [
            ["type": "Button", "label": "OK", "rect": ["x": 10, "y": 10, "width": 20, "height": 20]],
        ]]
    }
}

struct OneDeviceHub: DeviceHub {
    let bridge: RecordingBridge
    let summary = DeviceSummary(id: "D1", name: "Test iPad", model: "iPad", systemVersion: "26.0", screenStreaming: true, cameraStreaming: false,
                                screenWidthPoints: 1032, screenHeightPoints: 1376, screenWidthPixels: 2064, screenHeightPixels: 2752,
                                orientation: "up", agentBridgeURL: "http://192.0.2.10:8100", agentBridgeReady: true)
    func listDevices() async -> [DeviceSummary] { [summary] }
    func screenshot(deviceId: String?, maxWidth: Int?) async throws -> Screenshot { Screenshot(png: Data([0x89, 0x50, 0x4E, 0x47]), source: .stream) }
    func cameraFrame(deviceId: String?, maxWidth: Int?) async throws -> Data { throw HubError.noCameraFrame }
    func agentBridge(deviceId: String?) async throws -> any AgentBridge {
        if let deviceId, deviceId != "D1" { throw HubError.unknownDevice(deviceId) }
        return bridge
    }
    func startScreenShare(deviceId: String?) async throws -> String { "Screen sharing started." }
    func stopScreenShare(deviceId: String?) async throws -> String { "Stopped." }
    func setCamera(deviceId: String?, on: Bool, position: CameraPosition?) async throws -> String { "Camera \(on ? "on" : "off") \(position?.rawValue ?? "default")" }
    func sendFile(deviceId: String?, path: String?, name: String?, data: Data?) async throws -> String { "Sent \(name ?? path ?? "") (\(data?.count ?? -1) bytes)" }
    func receivedFiles() async -> [ReceivedFileInfo] { [ReceivedFileInfo(name: "a.png", path: "/x/a.png", size: 3, receivedAt: Date(timeIntervalSince1970: 0), from: "iPad")] }
    func cameraCapabilities(deviceId: String?) async throws -> CameraCapabilities { CameraCapabilities(on: true, lenses: [.front], lens: .front) }
    func setCameraSettings(deviceId: String?, settings: CameraSettings) async throws -> CameraCapabilities {
        CameraCapabilities(on: true, lenses: [.front], lens: .front, zoom: settings.zoom ?? 1, error: settings.cinematic == true ? "Cinematic video is not available on this camera." : nil)
    }
}

func makeServer(hub: any DeviceHub, token: String = "secret") -> MCPServer {
    MCPServer(name: "device-mirroring", title: "Device Mirroring", version: "0.1.0", instructions: AgentToolbox.instructions,
              token: token, provider: AgentToolbox(hub: hub, settleDelay: .zero))
}

func post(_ server: MCPServer, _ body: JSONValue, token: String = "secret") async -> HTTPResponse {
    await server.handle(HTTPRequest(method: "POST", path: "/mcp", headers: ["authorization": "Bearer \(token)", "content-type": "application/json"], body: body.encoded()))
}

@Suite("MCP server")
struct MCPServerTests {
    @Test func initializeEchoesProtocolVersion() async throws {
        let server = makeServer(hub: EmptyHub())
        let res = await post(server, ["jsonrpc": "2.0", "id": 1, "method": "initialize",
                                      "params": ["protocolVersion": "2025-11-25", "clientInfo": ["name": "claude-code", "version": "2"], "capabilities": [:]]])
        #expect(res.status == 200)
        let json = try JSONValue.decode(res.body)
        #expect(json["id"] == 1)
        #expect(json["result"]?["protocolVersion"] == "2025-11-25")
        #expect(json["result"]?["serverInfo"]?["name"] == "device-mirroring")
        #expect(json["result"]?["capabilities"]?["tools"] != nil)
        #expect(json["result"]?["instructions"]?.stringValue?.contains("screenshot before every action") == true)
        #expect(json["result"]?["instructions"]?.stringValue?.contains("get_ui_tree") == true)
    }

    @Test func toolsListHasEveryTool() async throws {
        let res = await post(makeServer(hub: EmptyHub()), ["jsonrpc": "2.0", "id": "a", "method": "tools/list"])
        let tools = try #require(try JSONValue.decode(res.body)["result"]?["tools"]?.arrayValue)
        let names = Set(tools.compactMap { $0["name"]?.stringValue })
        let expected: Set<String> = ["list_devices", "get_device_info", "screenshot", "camera_frame", "get_ui_tree", "tap", "double_tap",
                                     "long_press", "swipe", "type_text", "press_button", "launch_app", "list_apps", "wait",
                                     "tap_element", "start_screen_share", "stop_screen_share", "start_camera", "stop_camera",
                                     "get_clipboard", "set_clipboard", "send_file_to_ipad", "list_received_files", "system_action", "press_shortcut", "get_orientation", "set_orientation",
                                     "get_camera_capabilities", "set_camera"]
        #expect(names == expected)
        for t in tools {
            #expect(t["inputSchema"]?["type"] == "object")
            #expect((t["description"]?.stringValue ?? "").isEmpty == false)
        }
    }

    @Test func toolCallWithNoDeviceIsAClearError() async throws {
        let server = makeServer(hub: EmptyHub())
        for (name, args) in [("screenshot", JSONValue.object([:])), ("tap", ["x": 10, "y": 20]), ("get_device_info", [:]), ("get_ui_tree", [:]),
                             ("start_screen_share", [:]), ("start_camera", [:]), ("tap_element", ["label": "OK"]), ("get_clipboard", [:])] {
            let res = await post(server, ["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": .string(name), "arguments": args]])
            let result = try #require(try JSONValue.decode(res.body)["result"])
            #expect(result["isError"] == true, "\(name)")
            let text = result["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
            #expect(text.contains("No device is connected"), "\(name): \(text)")
        }
        let list = await post(server, ["jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": ["name": "list_devices", "arguments": [:]]])
        let listResult = try JSONValue.decode(list.body)["result"]
        #expect(listResult?["isError"] == false)
    }

    @Test func authPathAndMethods() async {
        let server = makeServer(hub: EmptyHub())
        #expect(await post(server, ["jsonrpc": "2.0", "id": 1, "method": "ping"], token: "wrong").status == 401)
        #expect(await server.handle(HTTPRequest(method: "POST", path: "/mcp", body: Data())).status == 401)
        #expect(await server.handle(HTTPRequest(method: "POST", path: "/other", headers: ["authorization": "Bearer secret"])).status == 404)
        #expect(await server.handle(HTTPRequest(method: "GET", path: "/mcp", headers: ["authorization": "Bearer secret"])).status == 405)
        #expect(await server.handle(HTTPRequest(method: "DELETE", path: "/mcp", headers: ["authorization": "Bearer secret"])).status == 200)
    }

    @Test func notificationsBatchesAndErrors() async throws {
        let server = makeServer(hub: EmptyHub())
        #expect(await post(server, ["jsonrpc": "2.0", "method": "notifications/initialized"]).status == 202)
        let batch = await post(server, [["jsonrpc": "2.0", "id": 1, "method": "ping"], ["jsonrpc": "2.0", "method": "notifications/initialized"], ["jsonrpc": "2.0", "id": 2, "method": "nope"]])
        let arr = try #require(try JSONValue.decode(batch.body).arrayValue)
        #expect(arr.count == 2)
        #expect(arr[1]["error"]?["code"] == -32601)
        let bad = await server.handle(HTTPRequest(method: "POST", path: "/mcp", headers: ["authorization": "Bearer secret"], body: Data("{not json".utf8)))
        #expect(try JSONValue.decode(bad.body)["error"]?["code"] == -32700)
        let unknown = await post(server, ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "fly", "arguments": [:]]])
        #expect(try JSONValue.decode(unknown.body)["result"]?["isError"] == true)
    }
}

@Suite("Agent toolbox")
struct AgentToolboxTests {
    @Test func actionsReachTheBridge() async throws {
        let bridge = RecordingBridge()
        let box = AgentToolbox(hub: OneDeviceHub(bridge: bridge), settleDelay: .zero)
        #expect(await box.call("tap", arguments: ["x": 10, "y": 20.5]).isError == false)
        _ = await box.call("double_tap", arguments: ["x": 1, "y": 2])
        _ = await box.call("long_press", arguments: ["x": 1, "y": 2, "duration_ms": 1500])
        _ = await box.call("swipe", arguments: ["from_x": 1, "from_y": 2, "to_x": 3, "to_y": 4])
        _ = await box.call("type_text", arguments: ["text": "hello\n"])
        _ = await box.call("press_button", arguments: ["button": "volumeUp"])
        _ = await box.call("launch_app", arguments: ["bundle_id": "com.apple.Preferences"])
        #expect(await bridge.calls == ["tap 10.0 20.5", "doubleTap 1.0 2.0", "longPress 1.0 2.0 1.5", "swipe 1.0 2.0 3.0 4.0 0.3",
                                       "type hello\n", "press volumeUp", "launch com.apple.Preferences"])
    }

    @Test func validationAndImages() async {
        let box = AgentToolbox(hub: OneDeviceHub(bridge: RecordingBridge()), settleDelay: .zero)
        #expect(await box.call("tap", arguments: ["x": 10]).isError)
        #expect(await box.call("press_button", arguments: ["button": "power"]).isError)
        #expect(await box.call("tap", arguments: ["x": 1, "y": 1, "device_id": "nope"]).isError)
        let shot = await box.call("screenshot", arguments: [:])
        #expect(shot.content == [.image(Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png"), .text("Screenshot from the live stream.")])
        let cam = await box.call("camera_frame", arguments: [:])
        #expect(cam.isError)
        let tree = await box.call("get_ui_tree", arguments: [:])
        guard case .text(let t) = tree.content.first else { Issue.record("text expected"); return }
        #expect(t.contains("Button \"OK\" frame=(10,10,20,20) center=(20,20)"))
        let info = await box.call("get_device_info", arguments: [:])
        guard case .text(let i) = info.content.first else { Issue.record("text expected"); return }
        #expect(i.contains("\"agentBridgeURL\" : \"http://192.0.2.10:8100\""))
        #expect(i.contains("\"is_locked\" : false"))
        let wait = await box.call("wait", arguments: ["ms": 5])
        #expect(wait == .text("Waited 5 ms."))
    }
}

/// Starts the real HTTP server on 127.0.0.1 and talks to it with URLSession, like an MCP client would.
@Suite("MCP over HTTP")
struct MCPHTTPHarnessTests {
    @Test func endToEndOnLoopback() async throws {
        let server = makeServer(hub: EmptyHub(), token: "tok123")
        let http = HTTPServer(host: "127.0.0.1", port: 0) { await server.handle($0) }
        try http.start()
        defer { http.stop() }
        #expect(http.port != 0)
        let url = URL(string: "http://127.0.0.1:\(http.port)/mcp")!

        func call(_ body: JSONValue, token: String = "tok123") async throws -> (Int, JSONValue) {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            req.httpBody = body.encoded()
            let (data, res) = try await URLSession.shared.data(for: req)
            return ((res as! HTTPURLResponse).statusCode, (try? JSONValue.decode(data)) ?? .null)
        }

        let (s1, initRes) = try await call(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "harness", "version": "1"]]])
        #expect(s1 == 200 && initRes["result"]?["protocolVersion"] == "2025-06-18")
        let (s2, _) = try await call(["jsonrpc": "2.0", "method": "notifications/initialized"])
        #expect(s2 == 202)
        let (_, list) = try await call(["jsonrpc": "2.0", "id": 2, "method": "tools/list"])
        #expect(list["result"]?["tools"]?.arrayValue?.count == 29)
        let (_, shot) = try await call(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "screenshot", "arguments": [:]]])
        #expect(shot["result"]?["isError"] == true)
        #expect(shot["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("No device is connected") == true)
        let (s4, _) = try await call(["jsonrpc": "2.0", "id": 4, "method": "ping"], token: "bad")
        #expect(s4 == 401)
    }
}

/// A fake WebDriverAgent on loopback, to check the client's routes and bodies.
actor WDAStub {
    var log: [String] = []
    var sessions = 0
    var failNextTapWithInvalidSession = false

    func handle(_ r: HTTPRequest) -> HTTPResponse {
        let body = (try? JSONValue.decode(r.body)) ?? .null
        log.append("\(r.method) \(r.path) \(r.body.isEmpty ? "" : body.encodedString())")
        let sid = "S\(sessions)"
        switch (r.method, r.path) {
        case ("GET", "/status"): return .json(["value": ["ready": true, "state": "success"], "sessionId": .null])
        case ("POST", "/session"):
            sessions += 1
            return .json(["value": ["sessionId": .string("S\(sessions)"), "capabilities": [:]], "sessionId": .string("S\(sessions)")])
        case ("POST", "/session/\(sid)/wda/tap"):
            if failNextTapWithInvalidSession {
                failNextTapWithInvalidSession = false
                return .json(["value": ["error": "invalid session id", "message": "Session does not exist"]], status: 404)
            }
            return .json(["value": .null, "sessionId": .string(sid)])
        case ("GET", "/window/size"): return .json(["value": ["width": 1032, "height": 1376]])
        case ("POST", "/session/\(sid)/wda/apps/launch"):
            return .json(["value": ["error": "invalid argument", "message": "App with bundle identifier 'x' unknown"]], status: 400)
        default: return .json(["value": .null])
        }
    }

    func armInvalidSession() { failNextTapWithInvalidSession = true }
}

@Suite("WebDriverAgent client")
struct WDAClientTests {
    @Test func routesBodiesSessionsAndErrors() async throws {
        let stub = WDAStub()
        let http = HTTPServer(host: "127.0.0.1", port: 0) { await stub.handle($0) }
        try http.start()
        defer { http.stop() }
        let client = WDAClient(baseURL: WDAClient.url(host: "127.0.0.1", port: Int(http.port))!, timeout: 5)

        #expect(try await client.status()["ready"] == true)
        try await client.tap(x: 12, y: 34)
        #expect(try await client.windowSize() == CGSizeValue(width: 1032, height: 1376))
        try await client.typeText("hi")
        try await client.press(.home)
        try await client.swipe(fromX: 1, fromY: 2, toX: 3, toY: 4, seconds: 0.25)
        await stub.armInvalidSession()
        try await client.tap(x: 1, y: 1) // recreates the session once
        do {
            try await client.launchApp(bundleId: "x")
            Issue.record("expected an error")
        } catch {
            #expect(error.localizedDescription.contains("unknown"))
        }

        let log = await stub.log
        #expect(log.contains("POST /session/S1/wda/tap {\"x\":12,\"y\":34}"))
        #expect(log.contains("POST /session/S1/wda/keys {\"value\":[\"hi\"]}"))
        #expect(log.contains { $0.hasPrefix("POST /wda/homescreen") })
        #expect(log.contains { $0.hasPrefix("POST /session/S1/actions") && $0.contains("\"duration\":250") && $0.contains("pointerDown") })
        #expect(log.contains("POST /session/S2/wda/tap {\"x\":1,\"y\":1}"))
        #expect(log.filter { $0.hasPrefix("POST /session ") }.count == 2)
    }

    @Test func unreachableBridgeSaysHowToFix() async {
        let client = WDAClient(baseURL: URL(string: "http://127.0.0.1:1")!, timeout: 2)
        do {
            _ = try await client.status()
            Issue.record("expected an error")
        } catch {
            #expect(error.localizedDescription.contains("not reachable"))
            #expect(error.localizedDescription.contains("install-agent-bridge.sh"))
        }
    }

    @Test func ipv6URL() {
        #expect(WDAClient.url(host: "fe80::1")?.absoluteString == "http://[fe80::1]:8100")
        #expect(WDAClient.url(host: "192.168.1.5")?.absoluteString == "http://192.168.1.5:8100")
    }
}
