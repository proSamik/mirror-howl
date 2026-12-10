import Foundation
import Testing
@testable import MirrorHowlKit

/// Byte fixtures produced by pymobiledevice3 11.72 (create_xpc_wrapper, build_digitizer_event, RemoteXPCConnection's
/// handshake), so the native client sends exactly what the Python helper sent.
@Suite("CoreDevice protocol (RemoteXPC, RSD, Indigo HID)")
struct CoreDeviceProtocolTests {
    static func hex(_ s: String) -> Data {
        var d = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            d.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return d
    }

    let hostUUID = UUID(uuidString: "F4C0D9E4-4279-4ECC-83E3-5CD0C6A6F0C8")!

    @Test func digitizerEventsMatchPymobiledevice3() {
        let start = Self.hex("920bb029010100001c010000000000000100000000000000423713420500000000f000000c010000030000006d65737361676554797065000090000015000000496e6469676f4469676974697a65724576656e74000000007061796c6f61640000f000007c00000004000000706f696e744f6e650000000000f0000024000000020000007800000000500000000000000000e03f7900000000500000000000000000d03f6576656e745479706500000000400000000000000000000065646765000000000040000003000000000000007461726765740000004000000000000000000000666561747572654964656e7469666965720000000090000032000000636f6d2e6170706c652e636f72656465766963652e666561747572652e72656d6f74652e6869642e6469676974697a6572000000")
        #expect(XPCMessage.request(CoreDeviceProtocol.digitizer(x: 0.5, y: 0.25, phase: .start, edge: 3), id: 1).encoded() == start)
        let end = Self.hex("920bb029010100001c010000000000000500000000000000423713420500000000f000000c010000030000006d65737361676554797065000090000015000000496e6469676f4469676974697a65724576656e74000000007061796c6f61640000f000007c00000004000000706f696e744f6e650000000000f0000024000000020000007800000000500000000000000000f03f790000000050000000000000000000006576656e745479706500000000400000020000000000000065646765000000000040000000000000000000007461726765740000004000000000000000000000666561747572654964656e7469666965720000000090000032000000636f6d2e6170706c652e636f72656465766963652e666561747572652e72656d6f74652e6869642e6469676974697a6572000000")
        #expect(XPCMessage.request(CoreDeviceProtocol.digitizer(x: 1, y: 0, phase: .end), id: 5).encoded() == end)
        // Out of the panel is clamped to its edge (pymobiledevice3 refuses it).
        #expect(CoreDeviceProtocol.digitizer(x: 1.2, y: -0.1, phase: .end) == CoreDeviceProtocol.digitizer(x: 1, y: 0, phase: .end))
    }

    @Test func buttonAndPingRequestsMatchPymobiledevice3() {
        let home = Self.hex("920bb02901010000e0000000000000000300000000000000423713420500000000f00000d0000000030000006d65737361676554797065000090000012000000496e6469676f427574746f6e4576656e740000007061796c6f61640000f0000048000000030000007374617465000000004000000100000000000000757361676550616765000000004000000c000000000000007573616765436f6465000000004000004000000000000000666561747572654964656e746966696572000000009000002f000000636f6d2e6170706c652e636f72656465766963652e666561747572652e72656d6f74652e6869642e627574746f6e0000")
        #expect(XPCMessage.request(CoreDeviceProtocol.button(page: 0x0C, code: 0x40, state: .down), id: 3).encoded() == home)
        let list = Self.hex("920bb02901010100b8000000000000000100000000000000423713420500000000f00000a800000003000000666561747572654964656e7469666965720000000090000038000000636f6d2e6170706c652e636f72656465766963652e666561747572652e72656d6f74652e756e6976657273616c68696473657276696365006d6573736167655479706500009000000800000052657175657374007061796c6f61640000f000002400000001000000636f6e6e6563746564536572766963657300000000f000000400000000000000")
        #expect(XPCMessage.request(CoreDeviceProtocol.connectedServicesRequest, id: 1, wantingReply: true).encoded() == list)
    }

    @Test func rsdHandshakeMatchesPymobiledevice3() {
        let hs = Self.hex("920bb02901010000f0000000000000000100000000000000423713420500000000f00000e0000000050000004d6573736167655479706500009000000a00000048616e647368616b650000004d6573736167696e6750726f746f636f6c56657273696f6e00000000004000000700000000000000555549440000000000a00000f4c0d9e442794ecc83e35cd0c6a6f0c850726f70657274696573000000f000004c0000000200000052656d6f746558504356657273696f6e466c61677300000000400000060000000000000153656e73697469766550726f7065727469657356697369626c650000002000000100000053657276696365730000000000f000000400000000000000")
        #expect(XPCMessage.request(CoreDeviceProtocol.rsdHandshake(uuid: hostUUID), id: 1).encoded() == hs)
    }

    /// Every type pymobiledevice3 builds, encoded and decoded both ways (keys keep their order).
    @Test func allTypesRoundTrip() throws {
        let bytes = Self.hex("920bb0290101010014010000000000000400000000000000423713420500000000f00000040100000c0000006200000000200000010000006600000000200000000000006900000000300000fbffffffffffffff7500000000400000ffffffffffffffff6400000000500000000000000000f83f73000000009000000700000068c3a96c6c6f00006461746100000000008000000300000001020300757569640000000000a00000f4c0d9e442794ecc83e35cd0c6a6f0c86172720000e00000280000000300000000400000010000000000000000900000030000006162000000f0000004000000000000006e000000001000006e6573740000000000f0000014000000010000006b000000009000000200000076000000656d707479000000009000000100000000000000")
        let value: XPCValue = .dictionary([
            ("b", .bool(true)), ("f", .bool(false)), ("i", .int64(-5)), ("u", .uint64(.max)), ("d", .double(1.5)),
            ("s", .string("héllo")), ("data", .data(Data([1, 2, 3]))), ("uuid", .uuid(hostUUID)),
            ("arr", .array([.uint64(1), .string("ab"), .dictionary([])])), ("n", .null),
            ("nest", .dictionary([("k", .string("v"))])), ("empty", .string("")),
        ])
        #expect(XPCMessage.request(value, id: 4, wantingReply: true).encoded() == bytes)
        let (parsed, used) = try #require(try XPCMessage.parse(bytes + Data([9, 9])))
        #expect(used == bytes.count)
        #expect(parsed.id == 4 && parsed.flags.contains(.wantingReply))
        #expect(parsed.payload == value)
        #expect(parsed.payload?["nest"]?["k"]?.stringValue == "v")
        // Half a message is not an error, just not there yet.
        #expect(try XPCMessage.parse(bytes.prefix(100)) == nil)
        #expect(throws: XPCDecodeError.self) { try XPCMessage.parse(Data(repeating: 0, count: 24)) }
    }

    @Test func openingMatchesPymobiledevice3() {
        let opening = Self.hex("505249202a20485454502f322e300d0a0d0a534d0d0a0d0a00000c04000000000000030000006400040100000000000408000000000000ff000100000001040000000100002c000000000001920bb0290100000014000000000000000000000000000000423713420500000000f000000400000000000000000000010400000003000018000000000001920bb0290102000000000000000000000000000000000000000018000000000003920bb0290100400000000000000000000000000000000000")
        var s = RemoteXPCStream()
        #expect(s.openingBytes() == opening)
        // The first real request is message 1, then 3, 5...
        let first = s.requestBytes(.dictionary([("a", .bool(true))]))
        let second = s.requestBytes(.dictionary([("a", .bool(true))]))
        #expect(first.subdata(in: 25..<33) == Data([1, 0, 0, 0, 0, 0, 0, 0]))
        #expect(second.subdata(in: 25..<33) == Data([3, 0, 0, 0, 0, 0, 0, 0]))
        #expect(RemoteXPCStream.pingBytes(Data("12345678".utf8)) == Self.hex("0000080600000000003132333435363738"))
    }

    @Test func receivingFramesMessagesAndFlowControl() throws {
        var s = RemoteXPCStream()
        _ = s.openingBytes()
        // The peer's settings (initial window 1000), then a ping and a reply split over two DATA frames on stream 3.
        let settings = HTTP2Frame.settings([(4, 1000), (3, 50)]).encoded()
        let ping = HTTP2Frame(type: HTTP2Frame.ping, payload: Data("abcdefgh".utf8)).encoded()
        let reply = XPCMessage(flags: [.alwaysSet, .reply], id: 1, payload: .dictionary([("Port", .string("5000"))])).encoded()
        let part1 = HTTP2Frame(type: HTTP2Frame.data, stream: 3, payload: reply.prefix(30)).encoded()
        let part2 = HTTP2Frame(type: HTTP2Frame.data, stream: 3, payload: reply.dropFirst(30)).encoded()
        let empty = HTTP2Frame(type: HTTP2Frame.data, stream: 1, payload: XPCMessage(payload: .dictionary([])).encoded()).encoded()
        let all = settings + ping + empty + part1 + part2
        // Fed in awkward pieces, as TCP may deliver them.
        let r1 = try s.receive(all.prefix(7))
        #expect(r1.messages.isEmpty && !r1.settled)
        let r2 = try s.receive(all.dropFirst(7).prefix(40))
        #expect(r2.settled && r2.messages.isEmpty)
        // Settings and the peer's ping are acknowledged.
        #expect(r2.reply == HTTP2Frame(type: HTTP2Frame.settings, flags: 1).encoded() + HTTP2Frame(type: HTTP2Frame.ping, flags: 1, payload: Data("abcdefgh".utf8)).encoded())
        let r3 = try s.receive(all.dropFirst(47))
        #expect(r3.messages == [.dictionary([("Port", .string("5000"))])])
        // The opening spent 68 bytes of the root channel's window; the peer's initial window of 1000 leaves 932.
        #expect(s.canSend(932) && !s.canSend(933))
        _ = try s.receive(HTTP2Frame.windowUpdate(stream: 1, increment: 500).encoded())
        #expect(s.canSend(1432) && !s.canSend(1433))
        #expect(throws: RemoteXPCClosed.self) { try s.receive(HTTP2Frame(type: HTTP2Frame.goAway, payload: Data(count: 8)).encoded()) }
    }

    @Test func servicePortsFromPeerInfo() {
        let peer: XPCValue = .dictionary([
            ("Properties", .dictionary([("UniqueDeviceID", .string("x"))])),
            ("Services", .dictionary([
                (CoreDeviceProtocol.indigoService, .dictionary([("Port", .string("60123")), ("Properties", .dictionary([]))])),
                (CoreDeviceProtocol.universalHIDService, .dictionary([("Port", .uint64(60124))])),
                ("broken", .dictionary([])),
            ])),
        ])
        #expect(CoreDeviceProtocol.servicePorts(peerInfo: peer) == [CoreDeviceProtocol.indigoService: 60123, CoreDeviceProtocol.universalHIDService: 60124])
    }

    @Test func socketTableFindsRemotedsConnection() {
        func record(_ length: Int, _ kind: UInt32, _ fill: (inout [UInt8]) -> Void) -> Data {
            var b = [UInt8](repeating: 0, count: length)
            withUnsafeBytes(of: UInt32(length).littleEndian) { b.replaceSubrange(0..<4, with: $0) }
            withUnsafeBytes(of: kind.littleEndian) { b.replaceSubrange(4..<8, with: $0) }
            fill(&b)
            return Data(b) + Data(count: (8 - length % 8) % 8)
        }
        let addr = Data([0xfd, 0x9c, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1])
        var table = record(24, 0) { _ in }
        table += record(76, 0x001) { b in withUnsafeBytes(of: Int32(342).littleEndian) { b.replaceSubrange(68..<72, with: $0) } }
        table += record(100, 0x010) { b in
            b[16] = 0xE1; b[17] = 0x2E // port 57646, big-endian
            b[44] = 0x02
            b.replaceSubrange(48..<64, with: addr)
        }
        table += record(24, 0) { _ in }
        let entries = CoreDeviceProtocol.socketTable(table)
        #expect(entries == [.init(pid: 342, isIPv6: true, foreignAddress: addr, foreignPort: 57646)])
        #expect(CoreDeviceProtocol.socketTable(Data([1, 2])) == [])
    }

    @Test func nettopFallbackRows() {
        let csv = "time,,interface,state,\nremoted.342,,,\ntcp6 fd9c::2.50000<->fd9c::1.57646,utun4,Established,\ntcp6 fe80::1%utun4.1<->fe80::2%utun4.58783,utun4,Established,\ntcp6 fd9c::2.1<->fd9c::1.9,utun4,Closed,\nSafari.77,,,\ntcp4 10.0.0.2:5000<->10.0.0.1:443,en0,Established,\n"
        let rows = CoreDeviceProtocol.nettopConnections(csv: csv)
        #expect(rows.map(\.pid) == [342, 342, 77])
        #expect(rows.map(\.address) == ["fd9c::1", "fe80::2", "10.0.0.1"])
        #expect(rows.map(\.port) == [57646, 58783, 443])
    }

    @Test func remotedUUIDFromDumpstate() {
        let text = "Local device\n\tUUID: F4C0D9E4-4279-4ECC-83E3-5CD0C6A6F0C8\n\tMessaging Protocol Version: 7\n"
        #expect(CoreDeviceProtocol.remotedUUID(dumpstate: text) == hostUUID)
        #expect(CoreDeviceProtocol.remotedUUID(dumpstate: "nothing") == nil)
    }
}
