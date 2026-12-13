import Foundation
import Network
import Testing
@testable import MirrorHowlKit

@Suite("Camera control")
struct CameraControlTests {
    let caps = CameraCapabilities(on: true, lenses: [.front, .backWide, .backUltraWide], lens: .backWide, minZoom: 0.5, maxZoom: 10, zoom: 1,
                                  zoomSwitchOvers: [1, 2], cinematicSupported: true, cinematic: false, minAperture: 2, maxAperture: 16, aperture: 4.5,
                                  centerStageSupported: false, focusPointSupported: true, exposurePointSupported: true, minExposureBias: -8,
                                  maxExposureBias: 8, torchSupported: true, resolutions: [.hd720, .hd1080], resolution: .hd1080, frameRates: [30, 60],
                                  frameRate: 30, hdrSupported: true, stabilizationModes: ["standard", "cinematic"])

    @Test func roundTripsOnTheWire() throws {
        let s = CameraSettings(lens: .backUltraWide, zoom: 2, cinematic: true, aperture: 2.8, focusPoint: .init(x: 0.4, y: 0.6), torchLevel: 0.5, resolution: .hd1080, frameRate: 60)
        #expect(try Frame.json(.cameraSettings, s).decodeJSON(CameraSettings.self) == s)
        #expect(try Frame.json(.cameraCapabilities, caps).decodeJSON(CameraCapabilities.self) == caps)
        #expect(MessageType(rawValue: 0x45) == .cameraCapabilities && MessageType(rawValue: 0x46) == .cameraSettings)
        // Unset fields are left out of the JSON.
        #expect(!String(decoding: Frame.json(.cameraSettings, CameraSettings(zoom: 2)).payload, as: UTF8.self).contains("lens"))
    }

    @Test func filteringClampsAndDropsWhatDoesNotApply() {
        let (s, dropped) = CameraSettings(lens: .backTelephoto, zoom: 50, centerStage: true, exposureBias: -20, resolution: .uhd4K, frameRate: 120)
            .filtered(by: caps)
        #expect(s.lens == nil && s.zoom == 10 && s.centerStage == nil && s.exposureBias == -8)
        #expect(s.resolution == .hd1080 && s.frameRate == nil) // 4K falls back to the best available
        #expect(dropped.count == 4)
        #expect(dropped.contains("This device has no back telephoto camera."))
        // Blur needs Cinematic on; turning it on in the same change is fine.
        #expect(CameraSettings(aperture: 2.8).filtered(by: caps).settings.aperture == nil)
        #expect(CameraSettings(cinematic: true, aperture: 1).filtered(by: caps).settings.aperture == 2)
        // Switching lenses passes values through for the new camera to check.
        #expect(CameraSettings(lens: .front, zoom: 50).filtered(by: caps).settings.zoom == 50)
        // Turning things off is always allowed.
        #expect(CameraSettings(centerStage: false, torchLevel: 0).filtered(by: caps).dropped.isEmpty)
        #expect(CameraSettings().isEmpty)
    }

    @Test func bitRateGrowsWithResolution() {
        #expect(CameraResolution.hd720.bitRate(frameRate: 30) < CameraResolution.hd1080.bitRate(frameRate: 30))
        #expect(CameraResolution.uhd4K.bitRate(frameRate: 60) == 30_000_000)
        #expect(CameraLens.backUltraWide.position == .back)
    }
}

@Suite("Friendly errors")
struct FriendlyErrorTests {
    @Test func everyKindHasAShortPlainSentence() {
        let kinds: [FriendlyError.Kind] = [.localNetworkBlocked, .macNotFound, .wrongCode, .pairingClosed, .notPaired, .versionMismatch, .cameraDenied,
                                           .cameraBusy, .photosDenied, .noSpace(device: "iPhone"), .fileTooBig, .broadcastStopped, .stoppedFromMac,
                                           .locked(device: "iPad"), .cameraPaused,
                                           .cameraPausedOnMac(device: "iPhone"), .unknown]
        for k in kinds {
            let m = FriendlyError.message(k)
            #expect(!m.text.isEmpty && m.text.count < 110, "\(k)")
            #expect(m.text.hasSuffix("."), "\(k)")
            for bad in ["Error", "error", "-1", "NW", "POSIX", "OSStatus", "nil", "Optional"] { #expect(!m.text.contains(bad), "\(k): \(bad)") }
        }
        #expect(FriendlyError.message(.localNetworkBlocked).text == "Mirror Howl needs Local Network to find your Mac. Turn it on in Settings.")
        #expect(FriendlyError.message(.localNetworkBlocked).action == .openSettings)
        #expect(FriendlyError.message(.macNotFound, mac: "Samik's MacBook Air").text
                == "Can't reach Samik's MacBook Air. Open Mirror Howl on the Mac, wake it if it's asleep, and keep both on the same Wi-Fi.")
        #expect(FriendlyError.message(.macNotFound, mac: " ").text.hasPrefix("Can't reach your Mac."))
        #expect(FriendlyError.message(.macNotFound).action == .tryAgain) // never Open Settings: Local Network is fine
        #expect(!FriendlyError.message(.macNotFound).text.contains("Local Network"))
        #expect(FriendlyError.Action.tryAgain.title == "Try Again")
        #expect(FriendlyError.message(.cameraDenied).action == .openSettings)
        #expect(FriendlyError.message(.noSpace(device: "iPhone")).text == "Not enough space on this iPhone.")
        #expect(FriendlyError.message(.unknown).text == "Something went wrong. Try again.")
        #expect(FriendlyError.message(.cameraPausedOnMac(device: "iPhone")).text == "The iPhone camera pauses when Mirror Howl isn't open. Keep it open on the iPhone.")
        #expect(!FriendlyError.message(.macNotFound).needsUser) // wait ~10 s before showing
    }

    @Test func systemErrorsAreClassified() {
        #expect(FriendlyError.classify(NWError.posix(.ECONNREFUSED)) == .macNotFound)
        // Only the policy-denied DNS error means Local Network is off.
        #expect(FriendlyError.classify(NWError.dns(-65570)) == .localNetworkBlocked)
        #expect(FriendlyError.classify(NWError.dns(-65555)) == .macNotFound)
        #expect(FriendlyError.classify(NWError.dns(-65554)) == .macNotFound) // no such record: the Mac app is closed
        #expect(FriendlyError.classify(NWError.posix(.EPERM)) == .macNotFound)
        #expect(FriendlyError.classify(NWError.posix(.ENETDOWN)) == .macNotFound)
        #expect(FriendlyError.classify(CocoaError(.fileWriteOutOfSpace), device: "iPad") == .noSpace(device: "iPad"))
        #expect(FriendlyError.classify(NSError(domain: "AVFoundationErrorDomain", code: -11852)) == .cameraDenied)
        #expect(FriendlyError.classify(NSError(domain: "AVFoundationErrorDomain", code: -11804)) == .cameraBusy)
        #expect(FriendlyError.classify(NSError(domain: "com.apple.ReplayKit.RPRecordingErrorDomain", code: -5803)) == .broadcastStopped)
        #expect(FriendlyError.classify(NSError(domain: "Whatever", code: 42)) == .unknown)
        #expect(FriendlyError.classify(FileTransferError("x.mov is larger than the 2 GB limit.")) == .fileTooBig)
    }

    @Test func localNetworkIsBlamedOnlyWhenDenied() {
        #expect(FriendlyError.isLocalNetworkDenied(.dns(FriendlyError.policyDeniedCode)))
        #expect(FriendlyError.isLocalNetworkDenied(nil, unsatisfiedReason: .localNetworkDenied))
        #expect(FriendlyError.isLocalNetworkDenied(.posix(.ECONNREFUSED), unsatisfiedReason: .localNetworkDenied))
        #expect(!FriendlyError.isLocalNetworkDenied(nil))
        #expect(!FriendlyError.isLocalNetworkDenied(.dns(-65554)))
        #expect(!FriendlyError.isLocalNetworkDenied(.dns(-65537)))
        #expect(!FriendlyError.isLocalNetworkDenied(.posix(.ECONNREFUSED)))
        #expect(!FriendlyError.isLocalNetworkDenied(.posix(.ETIMEDOUT), unsatisfiedReason: .notAvailable))
        #expect(!FriendlyError.isLocalNetworkDenied(.posix(.EPERM), unsatisfiedReason: .wifiDenied))
    }

    @Test func reconnectStaysQuietThenSaysWhy() {
        // A Mac app restart takes about 9 s: nothing shown for the first 15 s.
        #expect(!ReconnectNotice.shouldShow(.macNotFound, failingFor: 0, userAsked: false))
        #expect(!ReconnectNotice.shouldShow(.macNotFound, failingFor: 9, userAsked: false))
        #expect(!ReconnectNotice.shouldShow(.macNotFound, failingFor: 14.9, userAsked: false))
        #expect(ReconnectNotice.shouldShow(.macNotFound, failingFor: 15, userAsked: false))
        // Try Again: the answer comes at once.
        #expect(ReconnectNotice.shouldShow(.macNotFound, failingFor: 1, userAsked: true))
        // Local Network off is said at once.
        #expect(ReconnectNotice.shouldShow(.localNetworkBlocked, failingFor: 0, userAsked: false))
        #expect(ReconnectNotice.shouldShow(.notPaired, failingFor: 0, userAsked: false))
    }

    @Test func macRowAgreesWithTheBanner() {
        #expect(ReconnectNotice.rowStatus(connected: true, problem: nil) == "Paired, connected")
        #expect(ReconnectNotice.rowStatus(connected: true, problem: .macNotFound) == "Paired, connected")
        #expect(ReconnectNotice.rowStatus(connected: false, problem: nil) == "Paired, connecting…")
        #expect(ReconnectNotice.rowStatus(connected: false, problem: .macNotFound) == "Paired, Mac not found")
        #expect(ReconnectNotice.rowStatus(connected: false, problem: .localNetworkBlocked) == "Paired, Local Network off")
        for kind: FriendlyError.Kind in [.macNotFound, .localNetworkBlocked, .notPaired, .versionMismatch] {
            let row = ReconnectNotice.rowStatus(connected: false, problem: kind)
            #expect(!FriendlyError.message(kind).text.contains(row.replacingOccurrences(of: "Paired, ", with: "")), "\(kind)")
            #expect(!row.contains("·"))
        }
    }

    @Test func macReasonsAreClassified() {
        #expect(FriendlyError.kind(fromText: "Wrong code. Check the 6 digits shown on the Mac.") == .wrongCode)
        #expect(FriendlyError.kind(fromText: "Pairing is not open. Click Pair new iPad on the Mac to get a code.") == .pairingClosed)
        #expect(FriendlyError.kind(fromText: "This Mac does not know this device any more.") == .notPaired)
        #expect(FriendlyError.kind(fromText: "Sharing was stopped from the Mac.") == .stoppedFromMac)
        #expect(FriendlyError.text(for: HubError("Plain already.")) == "Plain already.")
        #expect(FriendlyError.text(for: NSError(domain: NSOSStatusErrorDomain, code: -12903)) == "Something went wrong. Try again.")
    }
}

@Suite("Rotation and camera tools")
struct RotationTests {
    @Test func namesFromSpringBoardAndTheDevice() {
        for o in InterfaceOrientation.allCases { #expect(InterfaceOrientation(toolName: o.toolName) == o) }
        // UIInterfaceOrientation numbers, and device names crossed with interface names for landscape.
        #expect(InterfaceOrientation(springBoard: 3) == .landscapeRight && InterfaceOrientation(springBoard: 4) == .landscapeLeft)
        #expect(InterfaceOrientation(springBoard: 1) == .portrait && InterfaceOrientation(springBoard: 0) == nil)
        #expect(InterfaceOrientation(deviceOrientation: "landscapeLeft") == .landscapeRight)
        #expect(InterfaceOrientation(deviceOrientation: "faceUp") == nil)
        #expect(Rotation.toggled(.portrait) == .landscapeRight && Rotation.toggled(.landscapeLeft) == .portrait && Rotation.toggled(nil) == .landscapeRight)
    }

    @Test func fewestSteps() {
        // One left step: portrait to device landscapeLeft, which is interface landscapeRight (measured on the iPad).
        #expect(Rotation.steps(from: .portrait, to: .landscapeRight) == [.left])
        #expect(Rotation.steps(from: .portrait, to: .landscapeLeft) == [.right])
        #expect(Rotation.steps(from: .landscapeRight, to: .landscapeLeft) == [.left, .left])
        #expect(Rotation.steps(from: .landscapeRight, to: .portrait) == [.right])
        #expect(Rotation.steps(from: .portrait, to: .portrait).isEmpty)
    }

    @Test func outcomes() async throws {
        let s = FakeServices()
        #expect(try await Rotation.rotate(to: nil, services: s, settle: .zero) == .rotated(.landscapeRight))
        #expect(await s.log == ["rotate left"])
        #expect(try await Rotation.rotate(to: .landscapeRight, services: s, settle: .zero) == .unchanged(.landscapeRight))
        // The app stays in landscape: the device is turned back so it matches the screen again.
        await s.set(appRotates: false)
        #expect(try await Rotation.rotate(to: .portrait, services: s, settle: .zero) == .appDoesNotRotate)
        #expect(await s.log.suffix(2) == ["rotate right", "rotate left"])
        #expect(await s.device.orientation == .landscapeRight)
        // Rotation Lock: the device turns, the screen does not.
        await s.set(interface: .portrait, device: DeviceOrientationState(orientation: .portrait, rotationLocked: true))
        await s.set(appRotates: true)
        #expect(try await Rotation.rotate(to: .landscapeLeft, services: s, settle: .zero) == .rotationLocked)
        #expect(Rotation.Outcome.rotationLocked.message == "Turn off Rotation Lock in Control Center.")
        #expect(Rotation.Outcome.appDoesNotRotate.message == "This app doesn't rotate.")
    }

    @Test func deviceIgnoresTheTurn() async throws {
        // The iPhone answers every turn with the orientation it already had: say so, and do not turn it back.
        let s = FakeServices()
        await s.set(ignoresTurns: true)
        #expect(try await Rotation.rotate(to: .landscapeRight, services: s, settle: .zero) == .deviceDidNotTurn)
        #expect(await s.log == ["rotate left"])
        #expect(Rotation.Outcome.deviceDidNotTurn.message(device: "iPhone") == "The iPhone ignored the turn from the Mac. Turn it by hand.")
        // Rotation Lock on too: still the turn being ignored, not the lock, is why.
        await s.set(interface: .portrait, device: DeviceOrientationState(orientation: .portrait, rotationLocked: true))
        #expect(try await Rotation.rotate(to: .landscapeLeft, services: s, settle: .zero) == .deviceDidNotTurn)
    }

    @Test func tools() async {
        let hub = OneDeviceHub()
        let box = AgentToolbox(hub: hub, settleDelay: .zero)
        #expect(await box.call("get_orientation", arguments: [:]) == .text("portrait"))
        #expect(await box.call("set_orientation", arguments: ["orientation": "sideways"]).isError)
        guard case .text(let turned) = await box.call("set_orientation", arguments: ["orientation": "landscape_left"]).content.first else { Issue.record("text"); return }
        #expect(turned.hasPrefix("Rotated to landscape left."))
        #expect(await box.call("get_orientation", arguments: [:]) == .text("landscape_left"))
        let set = await box.call("set_camera", arguments: ["zoom": 2])
        guard case .text(let t) = set.content.first else { Issue.record("text"); return }
        #expect(!set.isError && t.contains("\"zoom\" : 2"))
        #expect(await box.call("set_camera", arguments: [:]).isError)
        #expect(await box.call("set_camera", arguments: ["cinematic": true]).isError)
        let s = AgentToolbox.cameraSettings(from: ["lens": "backUltraWide", "focus_x": 0.5, "focus_y": 0.25, "resolution": "1080p", "torch": 0])
        #expect(s.lens == .backUltraWide && s.focusPoint == .init(x: 0.5, y: 0.25) && s.exposurePoint == s.focusPoint && s.resolution == .hd1080 && s.torchLevel == 0)
    }
}

@Suite("Camera click to point")
struct CameraClickTests {
    @Test func fitFillAndMirror() throws {
        let view = CGSizeValue(width: 400, height: 400), pic = CGSizeValue(width: 1280, height: 720)
        // Fit: letterbox bars above and below (picture is 400 x 225, from y 87.5).
        let centre = try #require(CameraGeometry.picturePoint(viewPoint: .init(x: 200, y: 200), viewSize: view, pictureSize: pic, fill: false, mirrored: false))
        #expect(abs(centre.x - 0.5) < 1e-9 && abs(centre.y - 0.5) < 1e-9)
        #expect(CameraGeometry.picturePoint(viewPoint: .init(x: 200, y: 10), viewSize: view, pictureSize: pic, fill: false, mirrored: false) == nil)
        // Fill: cropped left and right (picture is 711 x 400).
        let left = try #require(CameraGeometry.picturePoint(viewPoint: .init(x: 0, y: 200), viewSize: view, pictureSize: pic, fill: true, mirrored: false))
        #expect(abs(left.x - (711.111 - 400) / 2 / 711.111) < 0.001)
        // Mirrored preview: the left of the view is the right of the picture.
        let m = try #require(CameraGeometry.picturePoint(viewPoint: .init(x: 0, y: 200), viewSize: view, pictureSize: pic, fill: true, mirrored: true))
        #expect(abs(m.x - (1 - left.x)) < 1e-9)
    }
}

@Suite("Latency measurement")
struct LatencyTests {
    @Test func clockSyncUsesTheFastestRoundTrip() throws {
        var sync = ClockSync()
        // Device clock is 1_000_000 µs ahead. Slow sample (20 ms RTT, asymmetric) and fast sample (2 ms RTT).
        sync.add(macSent: 100_000, macReceived: 120_000, device: 1_115_000)
        sync.add(macSent: 200_000, macReceived: 202_000, device: 1_201_000)
        #expect(sync.bestRTT == 2_000)
        #expect(sync.offset == 1_000_000)
        // A frame captured at device 1_300_000 and shown on the Mac at 340_000 took 40 ms.
        #expect(try #require(sync.latencyMilliseconds(deviceCapture: 1_300_000, macShown: 340_000)) == 40)
        #expect(ClockSync().latencyMilliseconds(deviceCapture: 1, macShown: 2) == nil)
    }

    @Test func percentiles() {
        var s = RollingStats(capacity: 5)
        for v in [10.0, 20, 30, 40, 50, 60] { s.add(v) } // keeps the last 5
        #expect(s.values == [20, 30, 40, 50, 60])
        #expect(s.percentile(50) == 40 && s.percentile(95) == 60 && s.percentile(0) == 20)
        #expect(RollingStats().percentile(50) == nil)
    }

    @Test func pingPongPayloads() throws {
        let ping = PingPayload.ping(now: 123)
        let pong = PingPayload.pong(echo: ping, now: 456)
        let parsed = try #require(PingPayload.parsePong(pong))
        #expect(parsed.sent == 123 && parsed.device == 456)
        #expect(PingPayload.parsePong(ping)?.device == nil) // an older app echoes only
        #expect(PathKind.label(interface: "awdl0") == "peer-to-peer" && PathKind.label(interface: "en0") == "Wi-Fi")
        #expect(MonoClock.nowMicros() > 0)
    }
}

@Suite("Pro camera settings")
struct ProCameraTests {
    var caps: CameraCapabilities {
        var c = CameraCapabilities(on: true, lenses: [.backWide], lens: .backWide, resolutions: [.hd1080], resolution: .hd1080,
                                   frameRates: [24, 25, 30, 60], frameRate: 30)
        c.manualExposureSupported = true; c.minISO = 32; c.maxISO = 3200; c.minShutter = 1.0 / 8000; c.maxShutter = 1.0 / 3
        c.manualFocusSupported = true; c.manualWhiteBalanceSupported = true; c.colorSpaces = ["sRGB", "HLG"]
        return c
    }

    @Test func clampsAndImpliesManualModes() {
        var s = CameraSettings(); s.iso = 99999; s.shutter = 2; s.lensPosition = 1.5; s.temperature = 50000
        let f = s.filtered(by: caps).settings
        #expect(f.iso == 3200 && abs(f.shutter! - 1.0 / 3) < 1e-9 && f.exposureMode == "manual")
        #expect(f.lensPosition == 1 && f.focusMode == "manual")
        #expect(f.temperature == 10000 && f.whiteBalance == "manual")
        var cs = CameraSettings(); cs.colorSpace = "appleLog"
        #expect(cs.filtered(by: caps).dropped == ["appleLog is not available on this camera."])
        #expect(CameraSettings(frameRate: 24).filtered(by: caps).settings.frameRate == 24)
    }

    @Test func unsupportedProIsDropped() {
        let plain = CameraCapabilities(on: true, lenses: [.front], lens: .front)
        var s = CameraSettings(); s.iso = 100; s.lensPosition = 0.5; s.whiteBalance = "tungsten"
        let (f, dropped) = s.filtered(by: plain)
        #expect(f.iso == nil && f.lensPosition == nil && f.whiteBalance == nil)
        #expect(dropped.count == 3)
        var auto = CameraSettings(); auto.exposureMode = "auto"; auto.whiteBalance = "auto"
        #expect(auto.filtered(by: plain).dropped.isEmpty)
        #expect(WhiteBalancePreset.temperatures["tungsten"] == 3200)
    }

    @Test func presetCapturesTheState() throws {
        var c = caps; c.exposureMode = "manual"; c.iso = 400; c.shutter = 1.0 / 50; c.whiteBalanceMode = "manual"; c.temperature = 4300; c.zoom = 2
        let p = CameraSettings.preset(from: c)
        #expect(p.iso == 400 && p.exposureMode == "manual" && p.temperature == 4300 && p.zoom == 2 && p.colorSpace == "sRGB")
        let data = try JSONEncoder().encode(["Studio": p])
        #expect(try JSONDecoder().decode([String: CameraSettings].self, from: data)["Studio"] == p)
    }
}

@Suite("Automatic Start Sharing")
struct AutoShareRuleTests {
    @Test func startsOnceOnTheFirstConnection() {
        var rule = AutoShareRule()
        #expect(rule.mayAutoStart(settingOn: true))
        #expect(!rule.mayAutoStart(settingOn: false))
        rule.autoStarting()
        rule.sharingConnected()
        // The broadcast crashed (no goodbye) or the device reconnected: not again this session.
        rule.sharingEnded(saidGoodbye: false, paused: false, locked: false)
        #expect(!rule.userStopped)
        #expect(!rule.mayAutoStart(settingOn: true))
    }

    @Test func aFailedAutomaticStartIsNotRetried() {
        var rule = AutoShareRule()
        rule.autoStarting()
        #expect(!rule.mayAutoStart(settingOn: true))
    }

    @Test func aStopIsRememberedAcrossSessions() {
        var rule = AutoShareRule()
        rule.autoStarting(); rule.sharingConnected()
        rule.sharingEnded(saidGoodbye: true, paused: false, locked: false) // Stop Sharing on the device
        #expect(rule.userStopped)
        // Mac app restart: a new session starts from the remembered stop.
        let next = AutoShareRule(userStopped: rule.userStopped)
        #expect(!next.mayAutoStart(settingOn: true))
    }

    @Test func stopFromTheMacIsRemembered() {
        var rule = AutoShareRule()
        rule.sharingConnected()
        rule.stoppedFromMac()
        rule.sharingEnded(saidGoodbye: true, paused: false, locked: false)
        #expect(!AutoShareRule(userStopped: rule.userStopped).mayAutoStart(settingOn: true))
    }

    @Test func aLockIsNotAStop() {
        var rule = AutoShareRule()
        rule.sharingConnected()
        rule.sharingEnded(saidGoodbye: true, paused: true, locked: false)
        rule.sharingEnded(saidGoodbye: true, paused: false, locked: true)
        #expect(!rule.userStopped)
        #expect(AutoShareRule(userStopped: rule.userStopped).mayAutoStart(settingOn: true))
    }

    @Test func startingAgainClearsTheStop() {
        var rule = AutoShareRule(userStopped: true)
        #expect(!rule.mayAutoStart(settingOn: true))
        rule.startRequested() // Start Sharing on the Mac or an agent
        #expect(!rule.userStopped)
        #expect(!rule.mayAutoStart(settingOn: true)) // started by hand this session: no automatic start on top
        var fromDevice = AutoShareRule(userStopped: true)
        fromDevice.sharingConnected() // Start Sharing in the device app
        #expect(AutoShareRule(userStopped: fromDevice.userStopped).mayAutoStart(settingOn: true))
    }

    @Test func aBroadcastThatKeptRunningUsesTheSessionsStart() {
        // The Mac app restarted while the device was sharing: the broadcast reconnects by itself.
        var rule = AutoShareRule()
        rule.sharingConnected()
        rule.sharingEnded(saidGoodbye: true, paused: false, locked: false) // then the person stops it
        #expect(!rule.mayAutoStart(settingOn: true))
    }
}
