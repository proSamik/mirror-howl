import Foundation
import Testing
@testable import MirrorKit

@Suite("Fast touch (CoreDevice HID)")
struct FastTouchTests {
    let land = CGSizeValue(width: 1408, height: 970)
    let port = CGSizeValue(width: 970, height: 1408)

    @Test func allFourOrientationsMatchTheVerifiedMapping() {
        // Landscape ("LANDSCAPE"): device point (704, 529) is portrait (441, 704), verified on the iPad.
        let n = NativeTouch.normalized(x: 704, y: 529, size: land, orientation: .landscapeRight)
        #expect(abs(n.x - 441.0 / 970) < 1e-9 && abs(n.y - 704.0 / 1408) < 1e-9)
        // It is the inverse of SystemUIFix's portrait-to-landscape conversion, for every orientation.
        for o in [InterfaceOrientation.landscapeRight, .landscapeLeft] {
            let p = SystemUIFix.landscapePoint(x: 300, y: 1100, portrait: port, orientation: o)
            let back = NativeTouch.normalized(x: p.x, y: p.y, size: land, orientation: o)
            #expect(abs(back.x - 300.0 / 970) < 1e-9 && abs(back.y - 1100.0 / 1408) < 1e-9, "\(o)")
        }
        let p = NativeTouch.normalized(x: 97, y: 140.8, size: port, orientation: .portrait)
        #expect(abs(p.x - 0.1) < 1e-9 && abs(p.y - 0.1) < 1e-9)
        let u = NativeTouch.normalized(x: 97, y: 140.8, size: port, orientation: .portraitUpsideDown)
        #expect(abs(u.x - 0.9) < 1e-9 && abs(u.y - 0.9) < 1e-9)
        // Clamped to the panel.
        #expect(NativeTouch.normalized(x: -5, y: 5000, size: port, orientation: .portrait) == (0, 1))
    }

    @Test func edgesAndPaths() {
        #expect(NativeTouch.edge(nx: 0.5, ny: 0.999) == .bottom)
        #expect(NativeTouch.edge(nx: 0.5, ny: 0.5) == .none)
        // App Switcher in landscape starts at the bottom of the screen as held: the native right edge.
        let steps = SystemGestures.appSwitcher(land)
        let path = NativeTouch.path(from: steps, size: land, orientation: .landscapeRight)
        #expect(path.first.map { NativeTouch.edge(nx: $0.x, ny: $0.y) } == .left || path.first.map { NativeTouch.edge(nx: $0.x, ny: $0.y) } == .right)
        // Timing: 250 + 700 ms of moves, then the 1 s hold.
        #expect(path.map(\.ms) == [0, 250, 950, 1950])
    }

    actor FakeInjector: TouchInjector {
        nonisolated var injectorName: String { "fast touch (CoreDevice)" }
        var ready = true
        var log: [String] = []
        func set(ready: Bool) { self.ready = ready }
        func isReady() async -> Bool { ready }
        func tap(nx: Double, ny: Double, hold: Double) async throws { log.append(String(format: "tap %.3f %.3f", nx, ny)) }
        func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws { log.append("path \(points.count) edge \(edge.rawValue)") }
        func button(_ name: HIDButton, hold: Double) async throws { log.append("button \(name.rawValue)") }
    }

    @Test func compositeRoutesTouchesToHIDAndTheRestToWDA() async throws {
        let wda = RecordingBridge()
        let fast = FakeInjector()
        let land = land
        let bridge = CompositeBridge(wda: wda, fast: fast, geometry: { (land, .landscapeRight) })
        try await bridge.tap(x: 704, y: 529)
        try await bridge.press(.volumeUp)
        try await bridge.lock()
        try await bridge.performTouch(SystemGestures.controlCenter(land))
        try await bridge.typeText("hi") // keyboard stays on WebDriverAgent
        let log = await fast.log
        #expect(log.first == "tap 0.455 0.500")
        #expect(log.contains("button volumeUp") && log.contains("button lock"))
        #expect(log.last?.hasPrefix("path") == true)
        #expect(await wda.calls == ["type hi"])
        #expect(await bridge.inputPathName() == "fast touch (CoreDevice)")
        // Not ready: everything falls back to WebDriverAgent.
        await fast.set(ready: false)
        try await bridge.tap(x: 1, y: 2)
        #expect(await wda.calls.last == "tap 1.0 2.0")
        #expect(await bridge.inputPathName() == "Agent Bridge")
        // No WebDriverAgent and no fast touch: a clear error.
        let none = CompositeBridge(wda: nil, fast: nil, geometry: { (land, .portrait) })
        await #expect(throws: HubError.self) { try await none.tap(x: 1, y: 1) }
    }

    @Test func toolRepliesNameThePath() async {
        let box = AgentToolbox(hub: OneDeviceHub(bridge: RecordingBridge()), settleDelay: .zero)
        guard case .text(let t) = await box.call("tap", arguments: ["x": 1, "y": 2]).content.first else { Issue.record("text"); return }
        #expect(t.contains("(via Agent Bridge)"))
        #expect(HIDButton.home.usage == (0x0C, 0x40) && HIDButton.volumeDown.usage == (0x0C, 0xEA))
    }
}

@Suite("Strip layout")
struct StripLayoutTests {
    @Test func overflowByWidth() {
        // An iPhone window at real size (about 400 pt) fits everything with 6 pt spacing.
        #expect(StripLayout.visible(windowWidth: 400).overflow.isEmpty)
        #expect(StripLayout.visible(windowWidth: 600).shown == StripLayout.displayOrder)
        #expect(StripLayout.visible(windowWidth: 1400).overflow.isEmpty)
        // Zoomed out iPhone (about 300 pt): Home, App Switcher, Spotlight and the Screen/Camera switch stay.
        let narrow = StripLayout.visible(windowWidth: 300)
        #expect(narrow.shown == [.home, .appSwitcher, .spotlight, .screenCamera])
        #expect(narrow.overflow == [.screenshot, .rotate])
        // Very narrow: only the top priorities, and "…" holds the rest.
        let tiny = StripLayout.visible(windowWidth: 200)
        #expect(tiny.shown == [.home, .appSwitcher])
        #expect(StripLayout.visible(windowWidth: 100).shown.isEmpty)
    }
}

@Suite("Settings migration")
struct SettingsMigrationTests {
    @Test func newWinsExceptMadeUpKeys() {
        let old: [String: String] = ["pairedDevices": "old-list", "windowZoom.D1": "0.8", "mcpToken": "OLD", "autoStartSharing": "1"]
        let new: [String: String] = ["mcpToken": "NEW-RANDOM", "autoStartSharing": "0", "newKey": "x"]
        let write = SettingsMigration.merge(old: old, new: new)
        #expect(write == ["pairedDevices": "old-list", "windowZoom.D1": "0.8", "mcpToken": "OLD"])
        // Nothing old: nothing to write. Nothing new: everything old.
        #expect(SettingsMigration.merge(old: [String: Int](), new: ["a": 1]).isEmpty)
        #expect(SettingsMigration.merge(old: ["a": 1, "b": 2], new: [String: Int]()) == ["a": 1, "b": 2])
        // Without the exception, new always wins.
        #expect(SettingsMigration.merge(old: ["mcpToken": "OLD"], new: ["mcpToken": "NEW"], preferOld: []).isEmpty)
    }
}

@Suite("Quick gestures over fast touch")
struct QuickGestureTests {
    actor PathRecorder: TouchInjector {
        nonisolated var injectorName: String { "fast touch (CoreDevice)" }
        var paths: [[NativeTouch.Point]] = []
        var buttons: [HIDButton] = []
        func isReady() async -> Bool { true }
        func tap(nx: Double, ny: Double, hold: Double) async throws {}
        func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws { paths.append(points) }
        func button(_ name: HIDButton, hold: Double) async throws { buttons.append(name) }
    }

    @Test func appSwitcherIsOneQuickSwipeAndAShortHold() async throws {
        let s = CGSizeValue(width: 402, height: 874)
        #expect(SystemGestures.fastAppSwitcher(s) == [.move(x: 201, y: 873, ms: 0), .down, .move(x: 201, y: 874 * 0.6, ms: 250), .pause(ms: 350), .up])
        let fast = PathRecorder()
        let wda = RecordingBridge()
        let bridge = CompositeBridge(wda: wda, fast: fast, geometry: { (s, .portrait) })
        #expect(await bridge.hasFastTouch())
        _ = try await SystemGestures.perform(.appSwitcher, bridge: bridge, family: .iphone)
        let path = try #require(await fast.paths.last)
        #expect(path.last?.ms == 600) // 250 ms move + 350 ms hold, not 2 s
        // The size came from the stream, not a WebDriverAgent round trip.
        #expect(await wda.calls.isEmpty)
        _ = try await SystemGestures.perform(.controlCenter, bridge: bridge, family: .iphone)
        #expect(await fast.paths.last?.last?.ms == 200)
        // Tuning overrides, clamped to sane values.
        let t = FastGestureTuning(switcherStop: 0.5, switcherMoveMs: 10, switcherHoldMs: 500, edgeSwipeMs: nil, homeSettleMs: nil)
        #expect(t.switcherStop == 0.5 && t.switcherMoveMs == 250 && t.switcherHoldMs == 500)
    }

    @Test func agentBridgeKeepsTheSlowShape() async throws {
        let wda = RecordingBridge()
        #expect(await wda.hasFastTouch() == false)
        _ = try await SystemGestures.perform(.appSwitcher, bridge: wda)
        #expect(await wda.calls.last?.contains("\"duration\":1000") == true)
    }
}

@Suite("Connection path")
struct ConnectionPathTests {
    @Test func labelsAndCompatibleAuthResult() throws {
        #expect(PathKind.friendly("peer-to-peer (awdl0)") == "Direct (peer-to-peer)")
        #expect(PathKind.friendly("Wi-Fi (en0)") == "Wi-Fi router")
        #expect(PathKind.isPeerToPeer(interface: "llw0") && !PathKind.isPeerToPeer(interface: "en0"))
        // An older Mac's answer has no connection field: still decodes.
        let old = try JSONDecoder().decode(AuthResult.self, from: Data(#"{"ok":true,"macName":"Mac"}"#.utf8))
        #expect(old.connection == nil)
        let frame = Frame.json(.connectionMode, ConnectionPreference(mode: .router))
        var parser = FrameParser()
        let back = try parser.append(frame.encoded())
        #expect(try back.first?.decodeJSON(ConnectionPreference.self).mode == .router)
    }
}

@Suite("UDP video")
struct UDPVideoTests {
    let key = UDPVideo.key(token: "TOKEN", salt: Data(repeating: 7, count: 32), deviceId: "D1", role: "broadcast")

    func frameBytes(_ n: Int, key: Bool) -> Data {
        VideoFrame(ptsMicroseconds: 1, isKeyframe: key, data: Data((0..<n).map { UInt8($0 & 0xFF) })).frame(channel: .screen).encoded()
    }

    @Test func roundTripSignedAndSmall() throws {
        var pz = UDPPacketizer(sessionId: 42, channel: 1, key: key)
        let bytes = frameBytes(5000, key: true)
        let grams = pz.packetize(bytes, keyframe: true, captureMicros: 9)
        #expect(grams.count == 5 && grams.allSatisfy { $0.count <= UDPVideo.maxDatagram })
        #expect(UDPPacket.sessionId(of: grams[0]) == 42)
        var r = UDPReassembler()
        var out: [UDPReassembler.Event] = []
        for g in grams.reversed() { out += r.add(try #require(UDPPacket.open(g, key: key)), now: 0) } // any order within a frame
        #expect(out == [.frame(bytes, keyframe: true)])
        var parser = FrameParser()
        #expect(try parser.append(bytes).first?.type == .videoFrame)
    }

    @Test func rejectsUnsignedOrTampered() {
        var pz = UDPPacketizer(sessionId: 1, channel: 1, key: key)
        var g = pz.packetize(frameBytes(100, key: true), keyframe: true, captureMicros: 0)[0]
        let other = UDPVideo.key(token: "OTHER", salt: Data(repeating: 7, count: 32), deviceId: "D1", role: "broadcast")
        #expect(UDPPacket.open(g, key: other) == nil)
        g[30] ^= 1
        #expect(UDPPacket.open(g, key: key) == nil)
        #expect(UDPPacket.open(Data(repeating: 0xD7, count: 10), key: key) == nil)
        // Bound to the device and role.
        #expect(UDPVideo.key(token: "TOKEN", salt: Data(repeating: 7, count: 32), deviceId: "D1", role: "app") != key)
    }

    @Test func lossDropsUntilKeyframe() throws {
        var pz = UDPPacketizer(sessionId: 1, channel: 1, key: key)
        var r = UDPReassembler()
        func feed(_ grams: [Data], skip: Set<Int> = [], now: UInt64 = 0) throws -> [UDPReassembler.Event] {
            var out: [UDPReassembler.Event] = []
            for (i, g) in grams.enumerated() where !skip.contains(i) { out += r.add(try #require(UDPPacket.open(g, key: key)), now: now) }
            return out
        }
        let k = frameBytes(3000, key: true), p1 = frameBytes(2000, key: false), p2 = frameBytes(100, key: false), k2 = frameBytes(100, key: true)
        #expect(try feed(pz.packetize(k, keyframe: true, captureMicros: 0)) == [.frame(k, keyframe: true)])
        // A piece of p1 is missing; p2 starts: p1 lost, p2 dropped (no keyframe yet).
        #expect(try feed(pz.packetize(p1, keyframe: false, captureMicros: 0), skip: [1]).isEmpty)
        #expect(try feed(pz.packetize(p2, keyframe: false, captureMicros: 0)) == [.lost])
        // A whole frame never arrived (gap), then the keyframe: lost, then shown.
        _ = pz.packetize(p2, keyframe: false, captureMicros: 0)
        #expect(try feed(pz.packetize(k2, keyframe: true, captureMicros: 0)) == [.lost, .frame(k2, keyframe: true)])
        // Deadline: a frame missing a piece for more than 30 ms is lost.
        _ = try feed(pz.packetize(p1, keyframe: false, captureMicros: 0), skip: [0], now: 1_000)
        #expect(r.tick(now: 20_000).isEmpty)
        #expect(r.tick(now: 40_000) == [.lost])
        let s = r.takeStats()
        #expect(s.lossPercent > 0 && s.received > 0)
        #expect(r.takeStats().lossPercent == 0)
    }
}

@Suite("Live touch")
struct LiveTouchTests {
    @Test func clickIsDownThenUpAtTheSamePlace() {
        var t = MouseTouchTracker()
        #expect(t.down(x: 100, y: 200, at: 0) == [.down(x: 100, y: 200)])
        #expect(t.drag(x: 102, y: 201, at: 0.05).isEmpty) // a shaky click is not a drag
        #expect(t.up(x: 102, y: 201, at: 0.09) == [.up(x: 100, y: 200)])
    }

    @Test func dragStreamsMovesAtMost120HzAndEndsAtTheRelease() {
        var t = MouseTouchTracker()
        var events = t.down(x: 0, y: 500, at: 0)
        events += t.drag(x: 10, y: 500, at: 0.010)   // past the slop, sent
        events += t.drag(x: 20, y: 500, at: 0.012)   // too soon, held
        events += t.drag(x: 30, y: 500, at: 0.014)   // replaces the held one
        #expect(t.hasPending)
        events += t.flush(at: 0.019)                 // the newest position always goes out
        events += t.drag(x: 300, y: 500, at: 0.030)
        events += t.up(x: 320, y: 500, at: 0.031)
        #expect(events == [.down(x: 0, y: 500), .move(x: 10, y: 500), .move(x: 30, y: 500), .move(x: 300, y: 500), .up(x: 320, y: 500)])
    }

    @Test func holdThenDragKeepsTheFingerDown() {
        var t = MouseTouchTracker()
        var events = t.down(x: 50, y: 50, at: 0)
        // 0.8 s still: nothing is sent, the finger stays down (the device sees a long press by itself).
        events += t.drag(x: 50, y: 51, at: 0.8)
        events += t.drag(x: 50, y: 150, at: 0.9)
        events += t.drag(x: 50, y: 152, at: 0.901) // held back...
        events += t.up(x: 50, y: 160, at: 0.902)   // ...and sent before the up
        #expect(events == [.down(x: 50, y: 50), .move(x: 50, y: 150), .move(x: 50, y: 152), .up(x: 50, y: 160)])
        // A second down without an up cancels the first touch.
        _ = t.down(x: 1, y: 1, at: 1)
        #expect(t.down(x: 2, y: 2, at: 2) == [.cancel, .down(x: 2, y: 2)])
    }

    @Test func trackpadScrollBecomesADragAndMomentumIsIgnored() {
        var s = ScrollTouchSynth(width: 402, height: 874)
        var events = s.scroll(phase: .began, dx: 0, dy: 0, pointerX: 200, pointerY: 400, at: 0)
        events += s.scroll(phase: .changed, dx: -30, dy: 0, pointerX: 200, pointerY: 400, at: 0.016)
        events += s.scroll(phase: .changed, dx: -60, dy: 0, pointerX: 200, pointerY: 400, at: 0.032)
        events += s.scroll(phase: .ended, dx: 0, dy: 0, pointerX: 200, pointerY: 400, at: 0.040)
        events += s.scroll(phase: .momentum, dx: -80, dy: 0, pointerX: 200, pointerY: 400, at: 0.06)
        #expect(events == [.down(x: 200, y: 400), .move(x: 170, y: 400), .move(x: 110, y: 400), .up(x: 110, y: 400)])
        // Kept on the screen.
        _ = s.scroll(phase: .began, dx: 0, dy: 0, pointerX: 10, pointerY: 10, at: 1)
        #expect(s.scroll(phase: .changed, dx: -500, dy: 0, pointerX: 10, pointerY: 10, at: 1.01) == [.move(x: 1, y: 10)])
    }

    @Test func mouseWheelLinesBecomeAShortDrag() {
        var s = ScrollTouchSynth(width: 402, height: 874)
        var events = s.scroll(phase: .wheel, dx: 0, dy: -1, pointerX: 200, pointerY: 400, at: 0)
        events += s.scroll(phase: .wheel, dx: 0, dy: -2, pointerX: 200, pointerY: 400, at: 0.05)
        events += s.tick(at: 0.1)  // not idle long enough
        events += s.tick(at: 0.2)
        #expect(events == [.down(x: 200, y: 400), .move(x: 200, y: 360), .move(x: 200, y: 280), .up(x: 200, y: 280)])
    }

    @Test func movesCoalesceButOrderStays() {
        let q: [LiveTouchEvent] = [.down(x: 0, y: 0), .move(x: 1, y: 1), .move(x: 2, y: 2), .move(x: 3, y: 3), .up(x: 4, y: 4), .down(x: 5, y: 5)]
        #expect(TouchQueue.coalesce(q) == [.down(x: 0, y: 0), .move(x: 3, y: 3), .up(x: 4, y: 4), .down(x: 5, y: 5)])
    }
}

@Suite("Live touch wire and fallback")
struct LiveTouchWireTests {
    @Test func positionsAreNativeAndEdgesMarked() {
        let land = CGSizeValue(width: 1408, height: 970)
        // Landscape: device point (704, 529) is native (441/970, 704/1408), as verified for taps.
        let b = LiveTouchWire.body(.move(x: 704, y: 529), touch: 3, size: land, orientation: .landscapeRight)
        #expect(b?["op"] == "move" && b?["touch"] == 3)
        #expect(abs((b?["x"]?.doubleValue ?? 0) - 441.0 / 970) < 1e-9 && abs((b?["y"]?.doubleValue ?? 0) - 0.5) < 1e-9)
        // A press on the bottom edge of a portrait iPhone is an edge touch (Home gesture).
        let phone = CGSizeValue(width: 402, height: 874)
        #expect(LiveTouchWire.body(.down(x: 201, y: 873), touch: 1, size: phone, orientation: .portrait)?["edge"] == .int(NativeTouch.Edge.bottom.rawValue))
        #expect(LiveTouchWire.body(.down(x: 201, y: 400), touch: 1, size: phone, orientation: .portrait)?["edge"] == 0)
        #expect(LiveTouchWire.body(.cancel, touch: 9, size: phone, orientation: .portrait) == ["op": "cancel", "touch": 9])
    }

    actor FailingInjector: TouchInjector {
        nonisolated var injectorName: String { "fast touch (CoreDevice)" }
        func isReady() async -> Bool { true }
        func tap(nx: Double, ny: Double, hold: Double) async throws { throw HubError("Fast touch did not answer.") }
        func path(_ points: [NativeTouch.Point], edge: NativeTouch.Edge) async throws { throw HubError("Fast touch did not answer.") }
        func button(_ name: HIDButton, hold: Double) async throws { throw HubError("Fast touch did not answer.") }
    }

    @Test func aStuckHelperFallsBackToTheAgentBridge() async throws {
        let wda = RecordingBridge()
        let s = CGSizeValue(width: 402, height: 874)
        let bridge = CompositeBridge(wda: wda, fast: FailingInjector(), geometry: { (s, .portrait) })
        try await bridge.tap(x: 10, y: 20)
        try await bridge.press(.home)
        #expect(await wda.calls.first == "tap 10.0 20.0")
        #expect(await wda.calls.count == 2)
        // Without WebDriverAgent the error is reported.
        let alone = CompositeBridge(wda: nil, fast: FailingInjector(), geometry: { (s, .portrait) })
        await #expect(throws: HubError.self) { try await alone.tap(x: 1, y: 1) }
    }
}
