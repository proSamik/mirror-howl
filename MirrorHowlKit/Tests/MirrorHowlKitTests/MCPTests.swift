import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Testing
@testable import MirrorHowlKit

/// A hub with nothing connected, like the Mac app right after launch.
struct EmptyHub: DeviceHub {
    func listDevices() async -> [DeviceSummary] { [] }
    func screenshot(deviceId: String?, maxWidth: Int?) async throws -> Screenshot { throw HubError.noDevice }
    func cameraFrame(deviceId: String?, maxWidth: Int?) async throws -> Data { throw HubError.noDevice }
    func control(deviceId: String?) async throws -> DeviceControl { throw HubError.noDevice }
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

/// Fast touch as a log: taps and paths in native 0...1 positions, buttons, keys.
actor FakeInjector: TouchInjector {
    nonisolated var injectorName: String { "fast touch (CoreDevice)" }
    var ready = true
    var log: [String] = []
    var paths: [[NativeTouch.Point]] = []
    var strokes: [KeyStroke] = []
    var failing = false
    func set(ready: Bool) { self.ready = ready }
    func set(failing: Bool) { self.failing = failing }
    func isReady() async -> Bool { ready }
    func tap(nx: Double, ny: Double, hold: Double) async throws {
        if failing { throw HubError("Fast touch did not answer.") }
        log.append(String(format: "tap %.3f %.3f %.2f", nx, ny, hold))
    }
    func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws {
        paths.append(points)
        log.append("path \(points.count) edge \(edge.rawValue)")
    }
    func button(_ name: HIDButton, hold: Double) async throws { log.append("button \(name.rawValue)") }
    func keys(_ s: [KeyStroke]) async throws {
        strokes += s
        log.append("keys \(s.count)")
    }
}

/// The device's CoreDevice services as a scripted fake: rotating moves the device, and the screen follows unless the
/// app does not rotate or Rotation Lock is on.
actor FakeServices: DeviceServices {
    var log: [String] = []
    var clipboard: String? = "device text"
    var locked = false
    var interface: InterfaceOrientation = .portrait
    var device = DeviceOrientationState(orientation: .portrait, rotationLocked: false)
    var appRotates = true
    /// Like the iPhone: the device keeps its orientation whatever it is told.
    var ignoresTurns = false
    func set(ignoresTurns: Bool) { self.ignoresTurns = ignoresTurns }
    func set(interface: InterfaceOrientation, device: DeviceOrientationState) { self.interface = interface; self.device = device }
    func set(appRotates: Bool) { self.appRotates = appRotates }
    func set(locked: Bool) { self.locked = locked }

    func launchApp(bundleId: String) async throws { log.append("launch \(bundleId)") }
    func installedApps() async throws -> [InstalledApp] { [InstalledApp(bundleId: "com.apple.Preferences", name: "Settings", running: true)] }
    func clipboardText() async throws -> String? { clipboard }
    func setClipboardText(_ text: String) async throws { clipboard = text; log.append("clipboard \(text)") }
    func screenshotPNG() async throws -> Data { Data([0x89, 0x50, 0x4E, 0x47]) }
    func isLocked() async throws -> Bool { locked }
    func interfaceOrientation() async throws -> InterfaceOrientation { interface }
    func deviceOrientation() async throws -> DeviceOrientationState { device }
    func rotate(_ step: RotationStep) async throws -> DeviceOrientationState {
        log.append("rotate \(step.rawValue)")
        if ignoresTurns { return device }
        let cycle = Rotation.leftCycle
        let i = cycle.firstIndex(of: device.orientation ?? .portrait) ?? 0
        device.orientation = cycle[(i + (step == .left ? 1 : 3)) % 4]
        if appRotates, !device.rotationLocked, let o = device.orientation { interface = o }
        return device
    }
}

struct OneDeviceHub: DeviceHub {
    let injector: FakeInjector
    let services: FakeServices
    var size = CGSizeValue(width: 1032, height: 1376)
    var orientation: InterfaceOrientation = .portrait
    /// The screen picture tools read; a 4-byte stand-in unless a test draws one.
    var png = Data([0x89, 0x50, 0x4E, 0x47])

    init(injector: FakeInjector = FakeInjector(), services: FakeServices = FakeServices(), size: CGSizeValue = CGSizeValue(width: 1032, height: 1376),
         orientation: InterfaceOrientation = .portrait, png: Data = Data([0x89, 0x50, 0x4E, 0x47])) {
        self.injector = injector; self.services = services; self.size = size; self.orientation = orientation; self.png = png
    }

    let summary = DeviceSummary(id: "D1", name: "Test iPad", model: "iPad", systemVersion: "27.0", screenStreaming: true, cameraStreaming: false,
                                screenWidthPoints: 1032, screenHeightPoints: 1376, screenWidthPixels: 2064, screenHeightPixels: 2752,
                                orientation: "up", controlReady: true)
    func listDevices() async -> [DeviceSummary] { [summary] }
    func screenshot(deviceId: String?, maxWidth: Int?) async throws -> Screenshot { Screenshot(png: png, source: .stream) }
    func cameraFrame(deviceId: String?, maxWidth: Int?) async throws -> Data { throw HubError.noCameraFrame }
    func control(deviceId: String?) async throws -> DeviceControl {
        if let deviceId, deviceId != "D1" { throw HubError.unknownDevice(deviceId) }
        let size = size, orientation = orientation
        return DeviceControl(touch: injector, services: services, geometry: { (size, orientation) })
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

/// A white screen picture with black text drawn at pixel positions (top left of each line), for text recognition.
enum TextPicture {
    static func png(width: Int, height: Int, lines: [(String, x: Double, y: Double, size: Double)]) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (text, x, y, size) in lines {
            let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
            let attributed = NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font,
                                                                           .init(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1)])
            ctx.textPosition = CGPoint(x: x, y: Double(height) - y - size * 0.8)
            CTLineDraw(CTLineCreateWithAttributedString(attributed), ctx)
        }
        let out = NSMutableData()
        let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dest)
        return out as Data
    }
}

func makeServer(hub: any DeviceHub, token: String = "secret") -> MCPServer {
    MCPServer(name: "mirror-howl", title: "Mirror Howl", version: "0.1.0", instructions: AgentToolbox.instructions,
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
        #expect(json["result"]?["serverInfo"]?["name"] == "mirror-howl")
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
                                     "get_camera_capabilities", "set_camera", "start_recording", "stop_recording", "set_device_sound"]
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
    @Test func actionsReachTheDevice() async throws {
        let hub = OneDeviceHub()
        let box = AgentToolbox(hub: hub, settleDelay: .zero)
        #expect(await box.call("tap", arguments: ["x": 516, "y": 344]).isError == false)
        _ = await box.call("double_tap", arguments: ["x": 0, "y": 0])
        _ = await box.call("long_press", arguments: ["x": 1032, "y": 1376, "duration_ms": 1500])
        _ = await box.call("swipe", arguments: ["from_x": 1, "from_y": 2, "to_x": 3, "to_y": 4])
        _ = await box.call("type_text", arguments: ["text": "Hi!\n"])
        _ = await box.call("press_button", arguments: ["button": "volumeUp"])
        let log = await hub.injector.log
        #expect(Array(log.prefix(4)) == ["tap 0.500 0.250 0.03", "tap 0.000 0.000 0.03", "tap 0.000 0.000 0.03", "tap 1.000 1.000 1.50"])
        #expect(log[4].hasPrefix("path ") && log[5] == "keys 4" && log[6] == "button volumeUp")
        #expect(await hub.injector.strokes == [KeyStroke(usage: 0x0B, modifiers: [0xE1]), KeyStroke(usage: 0x0C), KeyStroke(usage: 0x1E, modifiers: [0xE1]), KeyStroke(usage: 0x28)])
        _ = await box.call("launch_app", arguments: ["bundle_id": "com.apple.Preferences"])
        #expect(await hub.services.log == ["launch com.apple.Preferences"])
    }

    @Test func clipboardAppsAndShortcuts() async throws {
        let hub = OneDeviceHub()
        let box = AgentToolbox(hub: hub, settleDelay: .zero)
        #expect(await box.call("get_clipboard", arguments: [:]) == .text("device text"))
        _ = await box.call("set_clipboard", arguments: ["text": "héllo"])
        #expect(await hub.services.clipboard == "héllo")
        guard case .text(let apps) = await box.call("list_apps", arguments: [:]).content.first else { Issue.record("text"); return }
        #expect(apps.contains("\"bundleId\" : \"com.apple.Preferences\"") && apps.contains("\"running\" : true"))
        _ = await box.call("press_shortcut", arguments: ["key": "v", "modifiers": ["command"]])
        #expect(await hub.injector.strokes == [KeyStroke(usage: 0x19, modifiers: [0xE3])])
        let accents = await box.call("type_text", arguments: ["text": "café ☕"])
        #expect(accents.isError)
        guard case .text(let why) = accents.content.first else { Issue.record("text"); return }
        #expect(why.contains("\"é\"") && why.contains("set_clipboard"))
        #expect(await hub.injector.log.count == 1) // nothing typed
    }

    @Test func validationAndImages() async {
        let box = AgentToolbox(hub: OneDeviceHub(), settleDelay: .zero)
        #expect(await box.call("tap", arguments: ["x": 10]).isError)
        #expect(await box.call("press_button", arguments: ["button": "power"]).isError)
        #expect(await box.call("tap", arguments: ["x": 1, "y": 1, "device_id": "nope"]).isError)
        let shot = await box.call("screenshot", arguments: [:])
        #expect(shot.content == [.image(Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png"), .text("Screenshot from the live stream.")])
        let cam = await box.call("camera_frame", arguments: [:])
        #expect(cam.isError)
        let info = await box.call("get_device_info", arguments: [:])
        guard case .text(let i) = info.content.first else { Issue.record("text expected"); return }
        #expect(i.contains("\"controlReady\" : true"))
        #expect(i.contains("\"is_locked\" : false"))
        let wait = await box.call("wait", arguments: ["ms": 5])
        #expect(wait == .text("Waited 5 ms."))
    }

    @Test func notReadySaysWhy() async {
        let hub = OneDeviceHub()
        await hub.injector.set(ready: false)
        let box = AgentToolbox(hub: hub, settleDelay: .zero)
        let r = await box.call("tap", arguments: ["x": 1, "y": 2])
        #expect(r.isError)
        #expect(r == .error("Fast touch isn't ready for this device."))
        #expect(await box.call("get_clipboard", arguments: [:]).isError)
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
        #expect(list["result"]?["tools"]?.arrayValue?.count == 32)
        let (_, shot) = try await call(["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "screenshot", "arguments": [:]]])
        #expect(shot["result"]?["isError"] == true)
        #expect(shot["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("No device is connected") == true)
        let (s4, _) = try await call(["jsonrpc": "2.0", "id": 4, "method": "ping"], token: "bad")
        #expect(s4 == 401)
    }
}
