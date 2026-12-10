import Foundation
import Testing
@testable import MirrorHowlKit

@Suite("Wire protocol")
struct ProtocolTests {
    @Test func frameRoundTrip() throws {
        let frame = Frame(type: .ping, channel: .control, payload: Data([1, 2, 3, 4, 5, 6, 7, 8]))
        let bytes = frame.encoded()
        #expect(bytes.count == 4 + 2 + 8)
        #expect(Array(bytes.prefix(6)) == [0, 0, 0, 10, 0x30, 0])
        var parser = FrameParser()
        #expect(try parser.append(bytes) == [frame])
        #expect(parser.pendingByteCount == 0)
    }

    @Test func parserHandlesSplitAndJoinedChunks() throws {
        let a = Frame(type: .videoFrame, channel: .screen, payload: Data(repeating: 7, count: 1000))
        let b = Frame(type: .deviceInfo, channel: .control, payload: Data("{}".utf8))
        let c = Frame(type: .videoFrame, channel: .camera, payload: Data())
        let stream = a.encoded() + b.encoded() + c.encoded()
        var parser = FrameParser()
        var out: [Frame] = []
        // Feed in awkward chunk sizes, including 1 byte at a time.
        var i = stream.startIndex
        var sizes = [1, 3, 2, 500, 7, 1]
        while i < stream.endIndex {
            let n = sizes.isEmpty ? 97 : sizes.removeFirst()
            let end = min(i + n, stream.endIndex)
            out += try parser.append(Data(stream[i..<end]))
            i = end
        }
        #expect(out == [a, b, c])
        #expect(parser.pendingByteCount == 0)
    }

    @Test func parserRejectsOversizeFrames() {
        var parser = FrameParser()
        var bad = Data()
        bad.appendUInt32(UInt32(MirrorProtocol.maxFrameLength + 1))
        #expect(throws: ProtocolError.frameTooLarge(MirrorProtocol.maxFrameLength + 1)) { try parser.append(bad) }
    }

    @Test func parserRejectsUnknownTypeAndShortFrames() {
        var parser = FrameParser()
        #expect(throws: ProtocolError.unknownType(0x7F)) { try parser.append(Data([0, 0, 0, 2, 0x7F, 0])) }
        var parser2 = FrameParser()
        #expect(throws: ProtocolError.frameTooShort) { try parser2.append(Data([0, 0, 0, 1, 0x01])) }
        var parser3 = FrameParser()
        #expect(throws: ProtocolError.unknownChannel(9)) { try parser3.append(Data([0, 0, 0, 2, 0x01, 9])) }
    }

    @Test func jsonMessagesRoundTrip() throws {
        let hello = Hello(deviceId: "D1", deviceName: "iPad", token: "abc", role: .broadcast)
        let f = Frame.json(.hello, hello)
        #expect(f.type == .hello && f.channel == .control)
        #expect(try f.decodeJSON(Hello.self) == hello)
        // The share extension says so in its hello.
        let share = Hello(deviceId: "D1", deviceName: "iPad", token: "abc", role: .share)
        #expect(String(decoding: Frame.json(.hello, share).payload, as: UTF8.self).contains(#""role":"share""#))

        let info = DeviceInfo(deviceId: "D1", name: "iPad", model: "iPad", systemName: "iPadOS", systemVersion: "26.0",
                              screenWidthPoints: 1032, screenHeightPoints: 1376, screenWidthPixels: 2064, screenHeightPixels: 2752,
                              scale: 2, orientation: .left)
        #expect(try Frame.json(.deviceInfo, info).decodeJSON(DeviceInfo.self) == info)
        #expect(try Frame.json(.pairResult, PairResult(ok: true, token: "t", macName: "Mac")).decodeJSON(PairResult.self).token == "t")
    }

    @Test func broadcastPickerAndAppState() throws {
        // The Mac asks the app to open its picker (no payload); the app says when it comes to the front or leaves it.
        let open = Frame(type: .openBroadcastPicker, channel: .control, payload: Data())
        var parser = FrameParser()
        #expect(try parser.append(open.encoded()) == [open])
        #expect(MessageType.openBroadcastPicker.rawValue == 0x4C && MessageType.appState.rawValue == 0x4D)
        let state = Frame.json(.appState, AppState(inFront: true))
        #expect(String(decoding: state.payload, as: UTF8.self) == #"{"inFront":true}"#)
        #expect(try state.decodeJSON(AppState.self) == AppState(inFront: true))
        // The app asks the Mac to confirm the sheet it is opening (no payload).
        let confirm = Frame(type: .confirmBroadcastSheet)
        #expect(MessageType.confirmBroadcastSheet.rawValue == 0x4E)
        #expect(try parser.append(confirm.encoded()) == [confirm])
        // An older app's device info with the Wi-Fi address still reads.
        let old = #"{"deviceId":"D","name":"n","model":"iPad16,3","systemName":"iPadOS","systemVersion":"27","screenWidthPoints":1,"screenHeightPoints":2,"screenWidthPixels":3,"screenHeightPixels":4,"scale":2,"orientation":1,"wifiAddress":"192.168.1.23"}"#
        #expect(try JSONDecoder().decode(DeviceInfo.self, from: Data(old.utf8)).model == "iPad16,3")
    }

    @Test func videoConfigRoundTrip() throws {
        let sps = Data([0x67, 0x64, 0x00, 0x28, 0xAC]), pps = Data([0x68, 0xEE, 0x3C, 0x80])
        let config = VideoConfig(width: 1440, height: 1080, parameterSets: [sps, pps])
        let decoded = try VideoConfig(decoding: config.encoded())
        #expect(decoded == config)
        #expect(throws: ProtocolError.self) { try VideoConfig(decoding: Data([0, 0, 1])) }
        #expect(throws: ProtocolError.self) { try VideoConfig(decoding: config.encoded().dropLast(2)) }
    }

    @Test func videoFrameRoundTrip() throws {
        let avcc = NALUnits.joinAVCC([Data([0x65, 1, 2, 3]), Data([0x06, 9])])
        let frame = VideoFrame(ptsMicroseconds: 123_456_789_012, isKeyframe: true, orientation: .right, data: avcc)
        let decoded = try VideoFrame(decoding: frame.encoded())
        #expect(decoded == frame)
        #expect(NALUnits.splitAVCC(decoded.data).map { NALUnits.type(of: $0) } == [5, 6])
        let wire = frame.frame(channel: .screen)
        #expect(wire.type == .videoFrame && wire.channel == .screen)
    }

    @Test func avccSplitStopsAtTruncatedUnit() {
        var data = NALUnits.joinAVCC([Data([0x41, 1])])
        data.appendUInt32(100) // claims 100 bytes, has none
        #expect(NALUnits.splitAVCC(data).count == 1)
    }

    @Test func orientationFromCGValues() {
        #expect(DeviceOrientation(cgOrientationRawValue: 1) == .up)
        #expect(DeviceOrientation(cgOrientationRawValue: 3) == .down)
        #expect(DeviceOrientation(cgOrientationRawValue: 6) == .right)
        #expect(DeviceOrientation(cgOrientationRawValue: 8) == .left)
        #expect(DeviceOrientation.left.isLandscape && !DeviceOrientation.down.isLandscape)
    }
}

@Suite("Pairing")
struct PairingTests {
    @Test func codeAndTokenShapes() {
        for _ in 0..<50 {
            let code = Pairing.makeCode()
            #expect(code.count == 6 && code.allSatisfy(\.isNumber))
        }
        let token = Pairing.makeToken()
        #expect(token.count == 64 && token.allSatisfy(\.isHexDigit))
        #expect(Pairing.makeToken() != token)
        #expect(Pairing.normalize(code: " 123-456 ") == "123456")
    }

    @Test func pairsWithRightCodeThenAuthenticates() {
        var book = PairingBook()
        let now = Date()
        book.openWindow(now: now, code: "123456")
        let outcome = book.pair(PairRequest(deviceId: "D1", deviceName: "My iPad", code: "123 456"), now: now.addingTimeInterval(10), token: "tok")
        #expect(outcome == .paired(PairedDevice(deviceId: "D1", name: "My iPad", token: "tok", pairedAt: now.addingTimeInterval(10))))
        #expect(book.code == nil) // one use
        #expect(book.authenticate(Hello(deviceId: "D1", deviceName: "x", token: "tok", role: .app)) != nil)
        #expect(book.authenticate(Hello(deviceId: "D1", deviceName: "x", token: "bad", role: .app)) == nil)
        #expect(book.authenticate(Hello(deviceId: "D2", deviceName: "x", token: "tok", role: .app)) == nil)
        book.forget(deviceId: "D1")
        #expect(book.devices.isEmpty)
    }

    @Test func rejectsWrongExpiredAndTooManyAttempts() {
        var book = PairingBook()
        let now = Date()
        // Not open.
        guard case .rejected = book.pair(PairRequest(deviceId: "D", deviceName: "i", code: "000000"), now: now) else { Issue.record("should reject"); return }
        // Expired.
        book.openWindow(now: now, lifetime: 60, code: "111111")
        guard case .rejected = book.pair(PairRequest(deviceId: "D", deviceName: "i", code: "111111"), now: now.addingTimeInterval(61)) else { Issue.record("should expire"); return }
        // Attempts.
        book.openWindow(now: now, code: "222222")
        for _ in 0..<4 { _ = book.pair(PairRequest(deviceId: "D", deviceName: "i", code: "999999"), now: now) }
        #expect(book.code != nil)
        _ = book.pair(PairRequest(deviceId: "D", deviceName: "i", code: "999999"), now: now)
        #expect(book.code == nil)
        guard case .rejected = book.pair(PairRequest(deviceId: "D", deviceName: "i", code: "222222"), now: now) else { Issue.record("window should be closed"); return }
        #expect(book.devices.isEmpty)
    }

    @Test func repairingReplacesOldToken() {
        var book = PairingBook()
        book.openWindow(code: "123123")
        _ = book.pair(PairRequest(deviceId: "D1", deviceName: "a", code: "123123"), token: "one")
        book.openWindow(code: "456456")
        _ = book.pair(PairRequest(deviceId: "D1", deviceName: "a", code: "456456"), token: "two")
        #expect(book.devices.count == 1 && book.devices[0].token == "two")
    }
}
