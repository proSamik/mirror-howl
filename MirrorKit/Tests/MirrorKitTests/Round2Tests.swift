import Foundation
import Testing
@testable import MirrorKit

/// Numbers from the device: iPad in landscape, 1408 x 970 pt (portrait width 970).
let landscapeScreen = CGSizeValue(width: 1408, height: 970)
let portraitScreen = CGSizeValue(width: 970, height: 1408)

/// SpringBoard tree as WebDriverAgent reports it in landscape: everything in portrait points.
func springboardTree(okCenter: (Double, Double) = (441, 704), startCenter: (Double, Double)? = nil, stoppedAlert: Bool = true) -> JSONValue {
    func button(_ label: String, _ c: (Double, Double)) -> JSONValue {
        ["type": "XCUIElementTypeButton", "label": .string(label), "isVisible": "1",
         "rect": ["x": .double(c.0 - 50), "y": .double(c.1 - 22), "width": 100, "height": 44]]
    }
    var alertChildren: [JSONValue] = []
    if stoppedAlert {
        alertChildren.append(["type": "StaticText", "label": "Live Broadcast to Device Mirroring has stopped", "isVisible": "1",
                              "rect": ["x": 360, "y": 600, "width": 250, "height": 40]])
        alertChildren.append(button("OK", okCenter))
    }
    if let startCenter { alertChildren.append(button("Start Sharing", startCenter)) }
    return ["type": "XCUIElementTypeApplication", "name": "SpringBoard", "isVisible": "1",
            "rect": ["x": 0, "y": 0, "width": 970, "height": 1408],
            "children": [["type": "Alert", "isVisible": "1", "rect": ["x": 335, "y": 560, "width": 300, "height": 240], "children": .array(alertChildren)]]]
}

@Suite("Landscape system UI fix")
struct SystemUIFixTests {
    @Test func pointMappingMatchesDevice() {
        let ok = SystemUIFix.landscapePoint(x: 441, y: 704, portrait: portraitScreen, orientation: .landscapeRight)
        #expect(ok.x == 704 && ok.y == 529)
        let start = SystemUIFix.landscapePoint(x: 403.5, y: 704, portrait: portraitScreen, orientation: .landscapeRight)
        #expect(start.x == 704 && start.y == 566.5)
        // The other landscape direction: x = H_port - y_port, y = x_port.
        let other = SystemUIFix.landscapePoint(x: 441, y: 704, portrait: portraitScreen, orientation: .landscapeLeft)
        #expect(other.x == 704 && other.y == 441)
        let same = SystemUIFix.landscapePoint(x: 1, y: 2, portrait: portraitScreen, orientation: .portrait)
        #expect(same.x == 1 && same.y == 2)
    }

    @Test func wdaOrientationNames() {
        #expect(InterfaceOrientation(wdaValue: "PORTRAIT") == .portrait)
        #expect(InterfaceOrientation(wdaValue: "LANDSCAPE") == .landscapeRight)
        #expect(InterfaceOrientation(wdaValue: "UIA_DEVICE_ORIENTATION_LANDSCAPERIGHT") == .landscapeLeft)
        #expect(InterfaceOrientation(wdaValue: "UIA_DEVICE_ORIENTATION_PORTRAIT_UPSIDEDOWN") == .portraitUpsideDown)
        #expect(InterfaceOrientation(wdaValue: "nonsense") == nil)
    }

    @Test func convertsPortraitSubtreeSoCentresAreTappable() throws {
        let (tree, converted) = SystemUIFix.normalize(springboardTree(), orientation: .landscapeRight, screen: landscapeScreen)
        #expect(converted == 4) // application, alert, text, button
        let ok = try #require(UITreeTrimmer.find("OK", type: "Button", in: UITreeTrimmer.elements(from: tree)).first)
        #expect(ok.centerX == 704 && ok.centerY == 529)
        #expect(ok.convertedFromPortrait)
        // Every converted frame is inside the landscape screen.
        for e in UITreeTrimmer.elements(from: tree) {
            #expect(e.x >= 0 && e.y >= 0 && e.x + e.width <= 1408 && e.y + e.height <= 970)
        }
    }

    @Test func leavesLandscapeAppTreeAlone() {
        let app: JSONValue = ["type": "Application", "rect": ["x": 0, "y": 0, "width": 1408, "height": 970], "children": [
            ["type": "Button", "label": "Back", "rect": ["x": 10, "y": 20, "width": 60, "height": 30]],
            // A tall view inside a landscape app is not system UI.
            ["type": "Other", "label": "Sidebar", "rect": ["x": 0, "y": 0, "width": 320, "height": 970]],
        ]]
        let (tree, converted) = SystemUIFix.normalize(app, orientation: .landscapeRight, screen: landscapeScreen)
        #expect(converted == 0 && tree == app)
        // Portrait: never converted.
        #expect(SystemUIFix.normalize(springboardTree(), orientation: .portrait, screen: portraitScreen).converted == 0)
    }

    @Test func mixedTreeConvertsOnlyThePortraitWindow() throws {
        let tree: JSONValue = ["type": "Application", "rect": ["x": 0, "y": 0, "width": 1408, "height": 970], "children": [
            ["type": "Button", "label": "Back", "rect": ["x": 10, "y": 20, "width": 60, "height": 30]],
            ["type": "Window", "rect": ["x": 0, "y": 0, "width": 970, "height": 1408], "children": [
                ["type": "Button", "label": "Start Sharing", "rect": ["x": 353.5, "y": 682, "width": 100, "height": 44]],
            ]],
        ]]
        let fixed = UITreeTrimmer.elements(from: SystemUIFix.normalize(tree, orientation: .landscapeRight, screen: landscapeScreen).tree)
        let back = try #require(UITreeTrimmer.find("Back", in: fixed).first)
        #expect(back.x == 10 && !back.convertedFromPortrait)
        let start = try #require(UITreeTrimmer.find("Start Sharing", in: fixed).first)
        #expect(start.centerX == 704 && start.centerY == 566.5)
    }

    @Test func findPrefersExactMatches() {
        let els = UITreeTrimmer.elements(from: springboardTree(startCenter: (403.5, 704)))
        #expect(UITreeTrimmer.find("ok", in: els).map(\.texts) == [["OK"]])
        #expect(UITreeTrimmer.find("has stopped", in: els).count == 1)
        #expect(UITreeTrimmer.find("Start", type: "XCUIElementTypeButton", in: els).count == 1)
        #expect(UITreeTrimmer.find("Start", type: "StaticText", in: els).isEmpty)
    }

    @Test func predicateIsQuoted() {
        #expect(WDAClient.predicate(text: "It's", type: "Button") == "(label == 'It\\'s' OR name == 'It\\'s' OR value == 'It\\'s') AND type == 'XCUIElementTypeButton'")
    }
}

@Suite("tap_element and screen sharing")
struct AutomationTests {
    @Test func tapElementUsesFixedCentreForSystemUI() async throws {
        let bridge = RecordingBridge()
        await bridge.set(tree: springboardTree())
        await bridge.set(window: landscapeScreen, orientation: .landscapeRight)
        let box = AgentToolbox(hub: OneDeviceHub(bridge: bridge), settleDelay: .zero)
        let r = await box.call("tap_element", arguments: ["label": "OK"])
        #expect(!r.isError)
        #expect(await bridge.calls == ["tap 704.0 529.0"])
        let tree = await box.call("get_ui_tree", arguments: [:])
        guard case .text(let t) = tree.content.first else { Issue.record("text"); return }
        #expect(t.contains("center=(704,529)"))
        #expect(t.contains("converted"))
    }

    @Test func tapElementUsesFindAndClickForAppElements() async throws {
        let bridge = RecordingBridge()
        await bridge.set(find: WDAClient.predicate(text: "Save", type: "Button"), ids: ["E1", "E2"])
        let box = AgentToolbox(hub: OneDeviceHub(bridge: bridge), settleDelay: .zero)
        #expect(await box.call("tap_element", arguments: ["label": "Save", "type": "Button", "index": 1]).isError == false)
        #expect(await bridge.calls == ["click E2"])
        let missing = await box.call("tap_element", arguments: ["label": "Nothing here"])
        #expect(missing.isError)
        let outOfRange = await box.call("tap_element", arguments: ["label": "Save", "type": "Button", "index": 5])
        #expect(outOfRange.isError)
    }

    @Test func startScreenShareRunsTheWholeFlow() async throws {
        let bridge = RecordingBridge()
        await bridge.set(window: landscapeScreen, orientation: .landscapeRight)
        await bridge.set(tree: springboardTree()) // leftover "has stopped" alert
        await bridge.set(find: ScreenShareAutomation.pickerIdentifier, ids: ["PICKER"])
        let streaming = Flag()
        // The device: OK closes the alert, the picker opens the sheet, Start Sharing starts frames.
        await bridge.set(onCall: { call, b in
            if call == "tap 704.0 529.0" { await b.set(tree: springboardTree(stoppedAlert: false)) }
            if call == "click PICKER" { await b.set(tree: springboardTree(startCenter: (403.5, 704), stoppedAlert: false)) }
            if call == "tap 704.0 566.5" { await streaming.set() }
        })
        var automation = ScreenShareAutomation(bridge: bridge, appBundleId: "app.test.MirrorPad", isStreaming: { await streaming.value })
        automation.pollInterval = .milliseconds(5)
        automation.settle = .zero
        let message = try await automation.start()
        #expect(message == "Screen sharing started.")
        #expect(await bridge.calls == ["tap 704.0 529.0", "activate app.test.MirrorPad", "click PICKER", "tap 704.0 566.5", "activate com.example.notes"])
    }

    @Test func leftoverSharingPanelIsClosedByTappingOutside() async throws {
        let bridge = RecordingBridge()
        await bridge.set(window: landscapeScreen, orientation: .landscapeRight)
        // The panel: a Stop Sharing button in the middle of the screen (app coordinates).
        let panel: JSONValue = ["type": "Application", "rect": ["x": 0, "y": 0, "width": 1408, "height": 970], "children": [
            ["type": "Button", "label": "Stop Sharing", "rect": ["x": 600, "y": 600, "width": 200, "height": 44]],
        ]]
        await bridge.set(tree: panel)
        await bridge.set(onCall: { call, b in if call == "tap 704.0 6.0" { await b.set(tree: ["type": "Application", "rect": ["x": 0, "y": 0, "width": 1408, "height": 970]]) } })
        var automation = ScreenShareAutomation(bridge: bridge, appBundleId: "x", isStreaming: { true })
        automation.settle = .zero
        #expect(await automation.dismissSharingPanel())
        #expect(await bridge.calls == ["tap 704.0 6.0"])
        // A button high on the screen: tap the top row on the other side.
        let high = UITreeTrimmer.Element(type: "Button", text: "Stop Sharing", x: 1100, y: 40, width: 200, height: 44, enabled: true, depth: 0)
        let p = ScreenShareAutomation.pointOutsidePanel(stopButton: high, screen: landscapeScreen)
        #expect(p.x < 200 && p.y == 6)
    }

    @Test func startScreenShareWhenLockedAsksForUnlock() async {
        let bridge = RecordingBridge()
        await bridge.set(locked: true)
        let automation = ScreenShareAutomation(bridge: bridge, appBundleId: "x", isStreaming: { false })
        do {
            _ = try await automation.start()
            Issue.record("expected locked error")
        } catch {
            #expect(error.localizedDescription.contains("The device is locked"))
            #expect(error.localizedDescription.contains("mirroring resumes on its own"))
        }
        #expect(await bridge.calls == ["unlock"]) // only a wake attempt, never a passcode
    }

    @Test func sheetThatNeverAppearsIsAClearError() async {
        let bridge = RecordingBridge()
        await bridge.set(find: ScreenShareAutomation.pickerIdentifier, ids: ["PICKER"])
        var automation = ScreenShareAutomation(bridge: bridge, appBundleId: "x", isStreaming: { false })
        automation.sheetTimeout = .milliseconds(50)
        automation.pollInterval = .milliseconds(5)
        automation.settle = .zero
        await #expect(throws: HubError.self) { try await automation.start() }
    }

    @Test func newToolsReachTheHubAndBridge() async {
        let bridge = RecordingBridge()
        let box = AgentToolbox(hub: OneDeviceHub(bridge: bridge), settleDelay: .zero)
        #expect(await box.call("get_clipboard", arguments: [:]) == .text("ipad text"))
        #expect(await box.call("set_clipboard", arguments: ["text": "hi"]).isError == false)
        #expect(await bridge.calls == ["clipboard hi"])
        #expect(await box.call("start_camera", arguments: ["position": "back"]) == .text("Camera on back"))
        #expect(await box.call("start_camera", arguments: ["position": "side"]).isError)
        #expect(await box.call("stop_camera", arguments: [:]) == .text("Camera off default"))
        #expect(await box.call("send_file_to_ipad", arguments: ["name": "a.txt", "content_base64": "aGk="]) == .text("Sent a.txt (2 bytes)"))
        #expect(await box.call("send_file_to_ipad", arguments: [:]).isError)
        #expect(await box.call("send_file_to_ipad", arguments: ["content_base64": "aGk="]).isError)
        guard case .text(let list) = await box.call("list_received_files", arguments: [:]).content.first else { Issue.record("text"); return }
        #expect(list.contains("a.png"))
    }
}

actor Flag {
    var value = false
    func set() { value = true }
}

@Suite("File transfer")
struct FileTransferTests {
    func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func roundTripThroughWireFrames() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("source.bin")
        let bytes = Data((0..<700_000).map { UInt8($0 % 251) })
        try bytes.write(to: src)
        let receiver = FileReceiver(directory: dir.appendingPathComponent("in"))
        var parser = FrameParser()
        var events: [FileReceiver.Event] = []
        var progress: [Int64] = []
        try await FileSender.send(fileAt: src, name: "photo.png", transferId: 7, contentType: "public.png", chunkSize: 100_000,
                                  send: { frame in
                                      for f in try parser.append(frame.encoded()) { if let e = receiver.handle(f) { events.append(e) } }
                                  }, progress: { sent, _ in progress.append(sent) })
        #expect(progress.last == 700_000 && progress.count == 7)
        guard case .started(let begin) = events.first else { Issue.record("no start"); return }
        #expect(begin == FileBegin(transferId: 7, name: "photo.png", size: 700_000, contentType: "public.png"))
        guard case .finished(_, let url, let ack) = events.last else { Issue.record("not finished: \(events)"); return }
        #expect(ack == FileAck(transferId: 7, ok: true, savedName: "photo.png"))
        #expect(try Data(contentsOf: url) == bytes)
        #expect(receiver.activeCount == 0)
        // No partial files left behind.
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("in").path)
        #expect(leftovers == ["photo.png"])
    }

    @Test func namesAreSafeAndUnique() throws {
        #expect(FileNames.sanitize("../../etc/passwd") == "passwd")
        #expect(FileNames.sanitize(".hidden") == "hidden")
        #expect(FileNames.sanitize("a\u{0}b:c.txt") == "abc.txt")
        #expect(FileNames.sanitize("") == "File")
        #expect(FileNames.sanitize("C:\\Users\\x\\report.pdf") == "report.pdf")
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data().write(to: dir.appendingPathComponent("a.txt"))
        try Data().write(to: dir.appendingPathComponent("a 2.txt"))
        #expect(FileNames.uniqueURL(in: dir, name: "a.txt").lastPathComponent == "a 3.txt")
        #expect(FileNames.uniqueURL(in: dir, name: "b").lastPathComponent == "b")
    }

    @Test func rejectsOversizeIncompleteAndCancelled() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let receiver = FileReceiver(directory: dir, maxSize: 10)
        guard case .failed(_, _, _, let ack)? = receiver.handle(.json(.fileBegin, FileBegin(transferId: 1, name: "big", size: 11), channel: .file)) else { Issue.record("should reject"); return }
        #expect(ack?.ok == false)

        _ = receiver.handle(.json(.fileBegin, FileBegin(transferId: 2, name: "x", size: 5), channel: .file))
        _ = receiver.handle(FileChunk.frame(transferId: 2, data: Data([1, 2])))
        guard case .failed(_, _, let msg, _)? = receiver.handle(.json(.fileEnd, FileEnd(transferId: 2), channel: .file)) else { Issue.record("should be incomplete"); return }
        #expect(msg.contains("incomplete"))

        _ = receiver.handle(.json(.fileBegin, FileBegin(transferId: 3, name: "y", size: 5), channel: .file))
        guard case .failed(_, _, _, let none)? = receiver.handle(FileChunk.frame(transferId: 3, data: Data(count: 6))) else { Issue.record("too much data"); return }
        #expect(none?.ok == false)

        _ = receiver.handle(.json(.fileBegin, FileBegin(transferId: 4, name: "z", size: 5), channel: .file))
        guard case .failed(_, _, _, let cancelAck)? = receiver.handle(.json(.fileCancel, FileEnd(transferId: 4), channel: .file)) else { Issue.record("cancel"); return }
        #expect(cancelAck == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test func senderRefusesFoldersAndHugeFiles() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        await #expect(throws: FileTransferError.self) {
            try await FileSender.send(fileAt: dir, transferId: 1, send: { _ in })
        }
        let f = dir.appendingPathComponent("f")
        try Data(count: 20).write(to: f)
        await #expect(throws: FileTransferError.self) {
            try await FileSender.send(fileAt: f, transferId: 1, maxSize: 10, send: { _ in })
        }
    }

    @Test func cameraMessagesRoundTrip() throws {
        let cmd = CameraCommand(on: true, position: .back)
        #expect(try Frame.json(.cameraCommand, cmd).decodeJSON(CameraCommand.self) == cmd)
        let status = CameraStatus(on: false, position: .front, error: "Camera access is off.")
        #expect(try Frame.json(.cameraStatus, status).decodeJSON(CameraStatus.self) == status)
        var parser = FrameParser()
        let chunk = FileChunk.frame(transferId: 9, data: Data([1, 2, 3]))
        let parsed = try parser.append(chunk.encoded())
        #expect(parsed.first?.channel == .file)
        #expect(try FileChunk.parse(parsed[0].payload).transferId == 9)
    }
}

/// New WebDriverAgent routes against a loopback stub.
actor WDAStub2 {
    var log: [String] = []
    func handle(_ r: HTTPRequest) -> HTTPResponse {
        log.append("\(r.method) \(r.path) \(r.body.isEmpty ? "" : String(decoding: r.body, as: UTF8.self))")
        switch (r.method, r.path) {
        case ("POST", "/session"): return .json(["value": ["sessionId": "S1"], "sessionId": "S1"])
        case ("GET", "/orientation"): return .json(["value": "LANDSCAPE"])
        case ("GET", "/wda/activeAppInfo"): return .json(["value": ["bundleId": "com.apple.Preferences", "pid": 3]])
        case ("GET", "/wda/locked"): return .json(["value": true])
        case ("POST", "/wda/getPasteboard"): return .json(["value": .string(Data("héllo".utf8).base64EncodedString())])
        case ("POST", "/session/S1/elements"):
            return .json(["value": [["ELEMENT": "E9", "element-6066-11e4-a07c-4f3d5f6b7a28": "E9"]]])
        default: return .json(["value": .null])
        }
    }
}

@Suite("WebDriverAgent client, round 2 routes")
struct WDAClientRound2Tests {
    @Test func newRoutes() async throws {
        let stub = WDAStub2()
        let http = HTTPServer(host: "127.0.0.1", port: 0) { await stub.handle($0) }
        try http.start()
        defer { http.stop() }
        let client = WDAClient(baseURL: WDAClient.url(host: "127.0.0.1", port: Int(http.port))!, timeout: 5)
        #expect(try await client.orientation() == .landscapeRight)
        #expect(try await client.activeAppBundleId() == "com.apple.Preferences")
        #expect(try await client.isLocked() == true)
        #expect(try await client.getClipboard() == "héllo")
        try await client.setClipboard("hi")
        try await client.unlock()
        #expect(try await client.findElements(using: "accessibility id", value: "broadcastPicker") == ["E9"])
        try await client.click(elementId: "E9")
        try await client.activateApp(bundleId: "app.x")
        let log = await stub.log
        #expect(log.contains("POST /wda/setPasteboard {\"content\":\"aGk=\",\"contentType\":\"plaintext\"}"))
        #expect(log.contains { $0.hasPrefix("POST /wda/unlock") })
        #expect(log.contains("POST /session/S1/elements {\"using\":\"accessibility id\",\"value\":\"broadcastPicker\"}"))
        #expect(log.contains { $0.hasPrefix("POST /session/S1/element/E9/click") })
        #expect(log.contains("POST /session/S1/wda/apps/activate {\"bundleId\":\"app.x\"}"))
    }
}
