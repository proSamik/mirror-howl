import Foundation
import Testing
@testable import MirrorKit

/// Numbers from the device: iPad in landscape, 1408 x 970 pt.
let landscapeScreen = CGSizeValue(width: 1408, height: 970)

@Suite("tap_element and get_ui_tree (text recognition)")
struct ScreenTextToolTests {
    /// A 1000 x 1400 px picture of a 500 x 700 pt screen with a few Settings rows.
    static let settings = TextPicture.png(width: 1000, height: 1400, lines: [
        ("Settings", 60, 80, 64), ("Wi-Fi", 120, 400, 44), ("General", 120, 560, 44), ("General Info", 120, 720, 44),
    ])

    @Test func treeListsTextInPoints() async throws {
        let hub = OneDeviceHub(size: CGSizeValue(width: 500, height: 700), png: Self.settings)
        let box = AgentToolbox(hub: hub, settleDelay: .zero)
        guard case .text(let t) = await box.call("get_ui_tree", arguments: [:]).content.first else { Issue.record("text"); return }
        #expect(t.contains("\"General\" frame=("))
        #expect(t.contains("\"Wi-Fi\""))
        // Reading order: the title first.
        #expect(t.components(separatedBy: "\n")[1].contains("Settings"))
    }

    @Test func tapElementTapsTheExactLineFirst() async throws {
        let hub = OneDeviceHub(size: CGSizeValue(width: 500, height: 700), png: Self.settings)
        let box = AgentToolbox(hub: hub, settleDelay: .zero)
        let r = await box.call("tap_element", arguments: ["label": "general"])
        #expect(r.isError == false)
        guard case .text(let t) = r.content.first else { Issue.record("text"); return }
        #expect(t.hasPrefix("Tapped \"General\" at ("))
        // "General" is drawn at y 560 to about 604 px: centre near 291 pt of 700.
        let log = await hub.injector.log
        let parts = try #require(log.first?.split(separator: " "))
        let ny = try #require(Double(parts[2]))
        #expect(abs(ny * 700 - 291) < 12)
    }

    @Test func nothingMatchingReturnsTheScreen() async throws {
        let hub = OneDeviceHub(size: CGSizeValue(width: 500, height: 700), png: Self.settings)
        let box = AgentToolbox(hub: hub, settleDelay: .zero)
        let r = await box.call("tap_element", arguments: ["label": "Bluetooth"])
        #expect(await hub.injector.log.isEmpty)
        guard case .image(let png, let mime) = r.content.first, case .text(let note) = r.content.last else { Issue.record("image and text"); return }
        #expect(mime == "image/png" && png.count > 100)
        #expect(note.contains("Nothing tapped") && note.contains("tap it by position"))
        let late = await box.call("tap_element", arguments: ["label": "General", "index": 5])
        guard case .text(let n2) = late.content.last else { Issue.record("text"); return }
        #expect(n2.contains("only 2 texts match"))
    }
}

/// A device that shows the Start Sharing sheet once the app opened its picker, and starts streaming once it is tapped.
actor SharingDevice {
    var pickerOpen = false
    var streaming = false
    var panelUp = false
    var stoppedAlert = false
    /// Seen on an iPhone: the alert ignored injected taps; Home closed it.
    var alertIgnoresTaps = false
    var log: [String] = []
    let sheet = ScreenTextItem(text: "Start Sharing", x: 400, y: 600, width: 200, height: 40)
    let stop = ScreenTextItem(text: "Stop Sharing", x: 900, y: 90, width: 160, height: 30) // below its title at y 40
    let ok = ScreenTextItem(text: "OK", x: 690, y: 500, width: 30, height: 20)

    func openPicker() { log.append("picker"); pickerOpen = !stoppedAlert }
    func set(stoppedAlert: Bool, ignoresTaps: Bool = false) { self.stoppedAlert = stoppedAlert; alertIgnoresTaps = ignoresTaps }
    func home() { log.append("home"); stoppedAlert = false }
    func screen() -> [ScreenTextItem] {
        if stoppedAlert { return [ScreenTextItem(text: "Live Broadcast to Device Mirroring has stopped", x: 500, y: 440, width: 400, height: 30), ok] }
        // The app's own buttons have the same words; they must never be taken for the sheet's.
        let own = ScreenTextItem(text: panelUp ? "Stop Sharing" : "Start Sharing", x: 100, y: 100, width: 150, height: 20)
        let title = ScreenTextItem(text: "Screen Sharing", x: 420, y: pickerOpen ? 520 : 40, width: 160, height: 30)
        if panelUp { return [own, title, stop] }
        return pickerOpen ? [own, title, sheet] : [own]
    }
    /// Taps in native 0...1 come from the fake injector; here the screen reacts to where they land (landscape 1408 x 970).
    func tapped(x: Double, y: Double) {
        log.append("tap \(Int(x.rounded())) \(Int(y.rounded()))")
        if stoppedAlert, abs(x - ok.centerX) < 30 { if !alertIgnoresTaps { stoppedAlert = false }; return }
        if pickerOpen, abs(x - sheet.centerX) < 100, abs(y - sheet.centerY) < 20 { pickerOpen = false; streaming = true; panelUp = true; return }
        if panelUp, abs(y - stop.centerY) > 200 { panelUp = false }
    }
}

/// Fast touch that forwards taps to a SharingDevice in landscape points.
actor TapForwarder: TouchInjector {
    let device: SharingDevice
    var paths = 0
    init(_ device: SharingDevice) { self.device = device }
    nonisolated var injectorName: String { "fast touch (CoreDevice)" }
    func isReady() async -> Bool { true }
    func tap(nx: Double, ny: Double, hold: Double) async throws {
        // landscapeRight: native (1 - v, u), so u = ny and v = 1 - nx.
        await device.tapped(x: ny * 1408, y: (1 - nx) * 970)
    }
    func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws { paths += 1 }
    func button(_ name: HIDButton, hold: Double) async throws { if name == .home { await device.home() } }
    func keys(_ strokes: [KeyStroke]) async throws {}
}

@Suite("Screen sharing from the Mac")
struct ScreenShareTests {
    func automation(_ device: SharingDevice, injector: TapForwarder, services: FakeServices = FakeServices(), inFront: Bool) -> ScreenShareAutomation {
        let control = DeviceControl(touch: injector, services: services, geometry: { (landscapeScreen, .landscapeRight) })
        var a = ScreenShareAutomation(control: control, openPicker: { await device.openPicker() }, readScreen: { await device.screen() },
                                      isStreaming: { await device.streaming }, appInFront: { inFront })
        a.pollInterval = .milliseconds(1)
        a.settle = .zero
        return a
    }

    @Test func tapsStartClosesThePanelAndGoesBack() async throws {
        let device = SharingDevice()
        let injector = TapForwarder(device)
        let message = try await automation(device, injector: injector, inFront: false).start()
        #expect(message == "Screen sharing started. Went back to the previous app.")
        let log = await device.log
        #expect(log.first == "picker")
        #expect(log.contains("tap 500 620"))
        #expect(await device.panelUp == false)
        #expect(await injector.paths == 1) // the swipe back
    }

    @Test func staysWhenTheAppWasInFrontAndAcceptsTheStoppedAlert() async throws {
        let device = SharingDevice()
        await device.set(stoppedAlert: true)
        let injector = TapForwarder(device)
        #expect(try await automation(device, injector: injector, inFront: true).start() == "Screen sharing started.")
        #expect(await device.log.filter { $0 == "picker" }.count == 2) // opened again after OK
        #expect(await injector.paths == 0)
    }

    @Test func homeClosesAnAlertThatIgnoresTaps() async throws {
        let device = SharingDevice()
        await device.set(stoppedAlert: true, ignoresTaps: true)
        #expect(try await automation(device, injector: TapForwarder(device), inFront: true).start() == "Screen sharing started.")
        #expect(await device.log.contains("home"))
    }

    @Test func lockedAsksForUnlock() async {
        let device = SharingDevice()
        let services = FakeServices()
        await services.set(locked: true)
        await #expect(throws: HubError.locked) { try await automation(device, injector: TapForwarder(device), services: services, inFront: true).start() }
        #expect(await device.log.isEmpty)
    }

    @Test func sheetThatNeverAppearsIsAClearError() async {
        let device = SharingDevice()
        var a = ScreenShareAutomation(control: DeviceControl(touch: TapForwarder(device), services: FakeServices(), geometry: { (landscapeScreen, .landscapeRight) }),
                                      openPicker: {}, readScreen: { [] }, isStreaming: { false }, appInFront: { true })
        a.timeout = .milliseconds(30)
        a.pollInterval = .milliseconds(5)
        await #expect(throws: HubError.self) { try await a.start() }
    }

    @Test func pointOutsideThePanel() {
        let high = ScreenTextItem(text: "Stop Sharing", x: 900, y: 90, width: 160, height: 30)
        #expect(ScreenShareAutomation.pointOutsidePanel(stopButton: high, screen: landscapeScreen) == (704, 970 * 0.88))
        // iPhone, measured: the panel's Stop Sharing at y 495 of 852; tap the empty top, below the island.
        let phone = ScreenTextItem(text: "Stop Sharing", x: 153, y: 488, width: 86, height: 15)
        #expect(ScreenShareAutomation.pointOutsidePanel(stopButton: phone, screen: CGSizeValue(width: 393, height: 852)) == (196.5, 852 * 0.12))
    }

    @Test func otherToolsReachTheHub() async {
        let box = AgentToolbox(hub: OneDeviceHub(), settleDelay: .zero)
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
