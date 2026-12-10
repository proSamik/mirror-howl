import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Pairing link (QR code)")
struct PairLinkTests {
    @Test func roundTripsWithAwkwardNames() throws {
        let link = PairLink(name: "Sam's Mac & Co+1", id: "A1B2", code: "042917", hosts: ["192.168.0.4", "10.0.0.2"], port: 54339)
        let text = link.url.absoluteString
        #expect(text.hasPrefix("mirrorhowl://pair?v=1&name=Sam's%20Mac%20%26%20Co%2B1&id=A1B2&code=042917"))
        #expect(text.hasSuffix("&hosts=192.168.0.4,10.0.0.2&port=54339"))
        #expect(PairLink(url: try #require(URL(string: text))) == link)
    }

    @Test func readsWhatOtherAppsWrite() throws {
        // Android builds the same link; spaces as %20, no hosts.
        let url = try #require(URL(string: "mirrorhowl://pair?v=1&name=Studio%20Mac&id=X&code=123%20456&hosts=&port="))
        let link = try #require(PairLink(url: url))
        #expect(link.name == "Studio Mac" && link.code == "123456" && link.hosts.isEmpty && link.port == nil)
    }

    @Test func rejectsOtherLinks() {
        for s in ["https://pair?v=1&name=M&code=123456", "mirrorhowl://other?v=1&name=M&code=123456",
                  "mirrorhowl://pair?v=2&name=M&code=123456", "mirrorhowl://pair?v=1&name=M&code=12345",
                  "mirrorhowl://pair?v=1&code=123456"] {
            #expect(PairLink(url: URL(string: s)!) == nil, "\(s)")
        }
    }

    @Test func localAddressesAreIPv4() {
        for a in NetworkAddresses.localIPv4() {
            #expect(a.split(separator: ".").count == 4 && a != "127.0.0.1")
        }
    }
}

@Suite("Sharing sheet fast tap")
struct SheetTapTests {
    @Test func learnsAndReplaysTheButtonInsideTheSheet() throws {
        let sheet = SheetFrame(x: 40, y: 300, width: 313, height: 260)
        let tap = try #require(SheetTap(tapX: 196.5, tapY: 495, sheet: sheet))
        let p = tap.point(in: SheetFrame(x: 40, y: 310, width: 313, height: 260)) // the sheet a little lower
        #expect(abs(p.x - 196.5) < 0.001 && abs(p.y - 505) < 0.001)
        #expect(SheetTap(tapX: 10, tapY: 495, sheet: sheet) == nil) // outside: not the sheet's button
        #expect(SheetTap.key(model: "iPhone17,3", landscape: false) == "iPhone17,3 portrait")
        #expect(MessageType.broadcastSheetShown.rawValue == 0x4F)
        #expect(try Frame.json(.broadcastSheetShown, sheet).decodeJSON(SheetFrame.self) == sheet)
    }
}

@Suite("Pairing code lockout")
struct LockoutTests {
    @Test func fiveWrongCodesLockUntilNewCode() {
        var book = PairingBook()
        book.openWindow(code: "111111")
        for _ in 0..<5 { _ = book.pair(PairRequest(deviceId: "D", deviceName: "x", code: "222222")) }
        #expect(book.code == nil && book.lockedOut)
        book.openWindow()
        #expect(!book.lockedOut && book.code != nil)
    }
}

@Suite("Device names told apart")
struct DeviceNamesTests {
    @Test func uniqueNamesStayAsTheyAre() {
        let d = DeviceNames.display([.init(id: "A", name: "iPad", model: "iPad16,3"), .init(id: "B", name: "iPhone", model: "iPhone17,3")])
        #expect(d == ["A": "iPad", "B": "iPhone"])
    }

    @Test func sameNameShowsTheModel() {
        let d = DeviceNames.display([.init(id: "A", name: "iPad", model: "iPad16,3"), .init(id: "B", name: "iPad", model: "iPad14,8")])
        #expect(d["A"] == "iPad (iPad Pro 11-inch (M4))" && d["B"] == "iPad (iPad Air 11-inch (M2))")
    }

    @Test func sameNameAndModelShowsAPieceOfTheId() {
        let d = DeviceNames.display([.init(id: "a1b2-c3", name: "iPad", model: "iPad16,3"), .init(id: "ff00-11", name: "iPad", model: "iPad16,3"),
                                     .init(id: "X", name: "iPad", model: "iPad14,8")])
        #expect(d["a1b2-c3"] == "iPad (A1B2)" && d["ff00-11"] == "iPad (FF00)" && d["X"] == "iPad (iPad Air 11-inch (M2))")
    }

    @Test func customNamesWinAndCanCollideToo() {
        let d = DeviceNames.display([.init(id: "A", name: "iPad", model: "iPad16,3", custom: "Studio"),
                                     .init(id: "B", name: "iPad", model: "iPad16,3"), .init(id: "C", name: "studio", model: "RMX3761")])
        #expect(d["B"] == "iPad" && d["A"] == "Studio (iPad Pro 11-inch (M4))" && d["C"] == "studio (RMX3761)")
        #expect(DeviceNames.display([.init(id: "A", name: "iPad", model: "", custom: "")])["A"] == "iPad")
    }
}

@Suite("Stopped broadcast alert")
struct StoppedAlertTests {
    @Test func wrappedIPhoneTextIsRecognized() {
        let lines = [ScreenTextItem(text: "Live Broadcast to Mirror Howl has", x: 60, y: 280, width: 260, height: 18),
                     ScreenTextItem(text: "stopped due to: Screen sharing was", x: 60, y: 300, width: 260, height: 18),
                     ScreenTextItem(text: "OK", x: 180, y: 350, width: 30, height: 18)]
        #expect(ScreenShareAutomation.isStoppedAlert(lines))
        #expect(!ScreenShareAutomation.isStoppedAlert([ScreenTextItem(text: "Start Sharing", x: 0, y: 0, width: 10, height: 10)]))
    }
}

@Suite("Refresh frames")
struct RefreshFrameTests {
    @Test func refreshFlagRoundTripsAndOldReadersSeeAKeyframe() throws {
        let f = VideoFrame(ptsMicroseconds: 7, isKeyframe: true, orientation: .up, data: Data([1, 2]), isRefresh: true)
        let back = try VideoFrame(decoding: f.encoded())
        #expect(back == f && back.isRefresh && back.isKeyframe)
        #expect(f.encoded()[8] == 3) // flags: keyframe | refresh
        #expect(try !VideoFrame(decoding: VideoFrame(ptsMicroseconds: 1, isKeyframe: false, data: Data()).encoded()).isRefresh)
    }
}

@Suite("Forward compatibility")
struct ForwardCompatibilityTests {
    @Test func unknownTypesAreSkippedOnlyWhenTrusted() throws {
        var unknown = Frame(type: .ping).encoded()
        unknown[4] = 0x7F // a type from a newer app
        let known = Frame(type: .ping, payload: Data([1])).encoded()
        var strict = FrameParser()
        #expect(throws: ProtocolError.unknownType(0x7F)) { try strict.append(unknown + known) }
        var trusted = FrameParser()
        trusted.skipsUnknown = true
        let frames = try trusted.append(unknown + known)
        #expect(frames.map(\.type) == [.ping] && frames[0].payload == Data([1]) && trusted.skippedTypes == [0x7F])
    }

    @Test func authResultCarriesFeatures() throws {
        let r = AuthResult(ok: true, macName: "Mac", features: [])
        #expect(String(decoding: Frame.json(.authResult, r).payload, as: UTF8.self).contains(#""features":[]"#))
        #expect(try JSONDecoder().decode(AuthResult.self, from: Data(#"{"ok":true}"#.utf8)).features == nil)
    }
}

@Suite("Android control messages")
struct AndroidControlTests {
    @Test func touchMatchesTheDocExample() {
        let f = AndroidTouch.frame(.down, x: 120.5, y: 300)
        let hex: String = f.encoded().map { String(format: "%02x", $0) }.joined()
        #expect(hex == "0000000c6000000042f1000043960000")
        #expect(MessageType.touch.rawValue == 0x60 && MessageType.controlState.rawValue == 0x67)
    }

    @Test func jsonMessages() throws {
        let g = AndroidGesture(id: 7, strokes: [.init(points: [.init(t: 0, x: 100, y: 200), .init(t: 50, x: 100, y: 200)])])
        let gjson = String(decoding: Frame.json(.gesture, g).payload, as: UTF8.self)
        #expect(gjson == #"{"id":7,"strokes":[{"points":[{"t":0,"x":100,"y":200},{"t":50,"x":100,"y":200}]}]}"#)
        #expect(String(decoding: Frame.json(.globalAction, AndroidGlobalAction(action: "home", id: 4)).payload, as: UTF8.self)
                == #"{"action":"home","id":4}"#)
        #expect(String(decoding: Frame.json(.inputText, AndroidInputText(id: 5, text: "hello", submit: true)).payload, as: UTF8.self)
                == #"{"id":5,"replace":false,"submit":true,"text":"hello"}"#)
        let r = try JSONDecoder().decode(AndroidControlResult.self, from: Data(#"{"error":"no field","id":5,"ok":false}"#.utf8))
        #expect(r == AndroidControlResult(id: 5, ok: false, error: "no field"))
        let s = try JSONDecoder().decode(AndroidControlState.self, from: Data(#"{"accessibility":true,"screenSharing":false}"#.utf8))
        #expect(s.accessibility && !s.screenSharing)
        #expect(AndroidGlobalAction.name(for: .appSwitcher) == "recents" && AndroidGlobalAction.name(for: .controlCenter) == "quickSettings")
    }

    @Test func treeItemsFromTheDocExample() throws {
        let json = #"{"id":6,"nodeCount":2,"orientation":1,"screenHeightPoints":800.0,"screenWidthPoints":360.0,"truncated":false,"windows":[{"active":true,"layer":2,"type":"application","title":"Settings","root":{"bounds":{"h":800.0,"w":360.0,"x":0.0,"y":0.0},"className":"FrameLayout","packageName":"com.android.settings","children":[{"bounds":{"h":48.0,"w":328.0,"x":16.0,"y":120.0},"className":"TextView","clickable":true,"text":"Wi-Fi","viewId":"title"}]}}]}"#
        let tree = try JSONDecoder().decode(AndroidUITree.self, from: Data(json.utf8))
        #expect(tree.items == [ScreenTextItem(text: "Wi-Fi", x: 16, y: 120, width: 328, height: 48)])
    }

    @Test func injectorSendsAGestureAndWaitsForItsResult() async throws {
        let inj = AndroidInjector()
        inj.screenSize = CGSizeValue(width: 360, height: 800)
        inj.controlOn = true
        inj.send = { frame in
            guard frame.type == .gesture, let g = try? frame.decodeJSON(AndroidGesture.self) else { return }
            #expect(g.strokes[0].points[0].x == 180 && g.strokes[0].points[0].y == 400)
            inj.handle(.json(.controlResult, AndroidControlResult(id: g.id, ok: true)))
        }
        try await inj.tap(nx: 0.5, ny: 0.5, hold: 0.03)
        #expect(await inj.isReady())
    }
}

@Suite("Android device info")
struct AndroidDeviceInfoTests {
    @Test func cornersAndCutoutDecode() throws {
        let json = #"{"appBundleId":"io.github.prosamik.mirrorhowl","cornerRadii":[24.0,24.0,24.0,24.0],"cutout":{"path":"M 0.4472 0.0 Z","rects":[[0.4472,0.0,0.1056,0.04]]},"deviceFamily":"android","deviceId":"A","displayCornerRadius":24.0,"model":"RMX3761","name":"realme","orientation":1,"scale":2.0,"screenHeightPixels":1600,"screenHeightPoints":800.0,"screenWidthPixels":720,"screenWidthPoints":360.0,"systemName":"Android","systemVersion":"15"}"#
        let info = try JSONDecoder().decode(DeviceInfo.self, from: Data(json.utf8))
        #expect(info.family == .android && info.cornerRadii == [24, 24, 24, 24])
        let up = try #require(info.cutout?.rects(turned: .up).first)
        #expect(up.x == 0.4472 && up.w == 0.1056)
        let left = try #require(info.cutout?.rects(turned: .left).first) // top edge now on the left
        #expect(left.x == 0 && abs(left.y - (1 - 0.4472 - 0.1056)) < 1e-9 && left.w == 0.04)
    }
}
