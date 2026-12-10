import Foundation
import XPC
import MirrorKit

/// Rides the tunnel macOS already keeps to a paired iPhone or iPad (remoted, over Wi-Fi or USB), with no root and no
/// Xcode: asks remotepairingd for the device's tunnel address and an assertion that keeps the tunnel up, then finds
/// the device's Remote Service Discovery (RSD) port from remoted's own connection. The recipe is pymobiledevice3's
/// remote/native_tunnel.py (GPL-3.0).
final class CoreDeviceTunnel: @unchecked Sendable {
    let udid: String
    private(set) var address = ""
    private let queue = DispatchQueue(label: "devicemirroring.remotepairing")
    private var browse: xpc_connection_t?
    private var device: xpc_connection_t?
    private var assertion: xpc_object_t?

    static let service = "com.apple.CoreDevice.remotepairingd"
    static let remotedPath = "/usr/libexec/remoted"
    /// remotepairingd's "already paired" answer to InitiatePairingCommand: nothing to do.
    static let alreadyPaired: Int64 = 1002

    private init(udid: String) { self.udid = udid }

    /// Finds the device, makes sure the Mac is paired with it and takes a tunnel assertion.
    static func open(udid: String) async throws -> CoreDeviceTunnel {
        let t = CoreDeviceTunnel(udid: udid)
        do {
            try await t.findDevice()
            try await t.takeAssertion()
            return t
        } catch {
            await t.close()
            throw error
        }
    }

    private func findDevice() async throws {
        let conn = xpc_connection_create_mach_service(Self.service, queue, 0)
        browse = conn
        let found = Once<XPCBox>()
        let want = udid
        // Devices arrive as events on the browse connection; the request itself only needs a reply channel.
        xpc_connection_set_event_handler(conn) { obj in
            if xpc_get_type(obj) == XPC_TYPE_ERROR {
                if obj === XPC_ERROR_CONNECTION_INVALID { found.fail(HubError("remotepairingd is not available on this Mac.")) }
                return
            }
            guard let info = obj.path("value", "deviceFound", "_0", "deviceInfo"), info.string("udid") == want,
                  let endpoint = xpc_dictionary_get_value(info, "endpoint") else { return }
            found.succeed(XPCBox(endpoint))
        }
        xpc_connection_activate(conn)
        let body = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_bool(body, "currentDevicesOnly", false)
        xpc_connection_send_message_with_reply(conn, Self.message("RemotePairing.BrowseRequest", body), queue) { _ in }
        let endpoint = try await found.wait(timeout: 5, timeoutError: HubError("This Mac is not paired with the device (remotepairingd does not list it)."))

        let dev = xpc_connection_create_from_endpoint(endpoint.object)
        xpc_connection_set_event_handler(dev) { _ in }
        xpc_connection_activate(dev)
        device = dev
    }

    private func takeAssertion() async throws {
        guard let dev = device else { return }
        let pairing = try await request(dev, "RemotePairing.InitiatePairingCommand") { xpc_dictionary_set_bool($0, "requireNonInteractive", false) }
        if let error = xpc_dictionary_get_value(pairing, "error") {
            // Compare the code: the message is localized.
            let code = xpc_dictionary_get_int64(error, "code")
            if code != Self.alreadyPaired {
                let text = error.path("userInfo")?.string("NSLocalizedDescription") ?? "unknown error"
                throw HubError("Pairing with the device failed (remotepairingd code \(code)): \(text)")
            }
        }
        let reply = try await request(dev, "RemotePairing.CreateAssertionCommand") { xpc_dictionary_set_int64($0, "flags", 0) }
        guard let response = xpc_dictionary_get_value(reply, "response") else {
            throw HubError("remotepairingd did not open the tunnel: \(Self.describe(reply))")
        }
        assertion = xpc_dictionary_get_value(response, "assertionIdentifier")
        guard let ip = response.path("info")?.string("tunnelIPAddress") else {
            throw HubError("remotepairingd opened the tunnel but did not say its address.")
        }
        address = ip
    }

    /// Releases the assertion (the tunnel may then go down) and ends the XPC connections.
    func close() async {
        if let dev = device, let id = assertion {
            _ = try? await request(dev, "RemotePairing.ReleaseAssertionRequest") { xpc_dictionary_set_value($0, "assertionIdentifier", id) }
        }
        assertion = nil
        if let device { xpc_connection_cancel(device) }
        if let browse { xpc_connection_cancel(browse) }
        device = nil
        browse = nil
    }

    // MARK: XPC

    /// remotepairingd speaks Swift-mangled messages: `{mangledTypeName, value}`.
    private static func message(_ type: String, _ body: xpc_object_t) -> xpc_object_t {
        let m = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(m, "mangledTypeName", type)
        xpc_dictionary_set_value(m, "value", body)
        return m
    }

    private func request(_ conn: xpc_connection_t, _ type: String, _ fill: (xpc_object_t) -> Void) async throws -> xpc_object_t {
        let body = xpc_dictionary_create(nil, nil, 0)
        fill(body)
        let reply = Once<XPCBox>()
        xpc_connection_send_message_with_reply(conn, Self.message(type, body), queue) { obj in
            if xpc_get_type(obj) == XPC_TYPE_ERROR { reply.fail(HubError("remotepairingd stopped answering (\(type)).")) }
            else { reply.succeed(XPCBox(obj)) }
        }
        return try await reply.wait(timeout: 10, timeoutError: HubError("remotepairingd did not answer \(type).")).object
    }

    private static func describe(_ obj: xpc_object_t) -> String {
        let p = xpc_copy_description(obj)
        defer { free(p) }
        return String(cString: p)
    }

    // MARK: The RSD port

    /// Candidate RSD ports: remoted's TCP connections to the tunnel address. Since macOS 27 the socket table shows
    /// other processes' sockets only to a binary whose ancestors are all Apple or Developer ID signed, so sysctl runs
    /// orphaned (its only ancestor is launchd); nettop, which is entitled to see every socket, is the slower fallback.
    func rsdPorts() async -> [Int] {
        guard let target = Self.ipv6Bytes(address) else { return [] }
        let table = CoreDeviceProtocol.socketTable(await Self.run("/bin/sh", [
            "-c", "/bin/sh -c \"$0\" &",
            "until [ \"$(/bin/ps -o ppid= -p $$)\" -eq 1 ]; do :; done; exec /usr/sbin/sysctl -b net.inet.tcp.pcblist_n",
        ]))
        if !table.isEmpty {
            return table.filter { $0.isIPv6 && $0.foreignAddress == target && Self.isRemoted($0.pid) }.map { Int($0.foreignPort) }
        }
        hidLog.info("socket table is empty, scanning with nettop")
        let csv = String(decoding: await Self.run("/usr/bin/nettop", ["-n", "-x", "-L", "1", "-m", "tcp", "-J", "interface,state"]), as: UTF8.self)
        return CoreDeviceProtocol.nettopConnections(csv: csv)
            .filter { Self.ipv6Bytes($0.address) == target && Self.isRemoted($0.pid) }.map(\.port)
    }

    /// The UUID the host's remoted uses in its RSD handshake (`remotectl dumpstate`), once per launch: the device
    /// must see the same peer on this tunnel, or iOS 27.2 closes the services it just advertised.
    static func remotedUUID() async -> UUID? {
        if let cached = remotedUUIDCache.value { return cached }
        let text = String(decoding: await run("/usr/libexec/remotectl", ["dumpstate"]), as: UTF8.self)
        let id = CoreDeviceProtocol.remotedUUID(dumpstate: text)
        remotedUUIDCache.value = id
        return id
    }
    private static let remotedUUIDCache = Locked<UUID?>(nil)

    private static func isRemoted(_ pid: Int32) -> Bool {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        return n > 0 && String(decoding: buf.prefix(Int(n)), as: UTF8.self) == remotedPath
    }

    static func ipv6Bytes(_ s: String) -> Data? {
        var a = in6_addr()
        guard inet_pton(AF_INET6, s.split(separator: "%").first.map(String.init) ?? s, &a) == 1 else { return nil }
        return withUnsafeBytes(of: &a) { Data($0) }
    }

    /// Runs a tool and returns what it printed (empty on failure, or after 10 s).
    static func run(_ path: String, _ args: [String]) async -> Data {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = args
                let out = Pipe()
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice
                guard (try? p.run()) != nil else { cont.resume(returning: Data()); return }
                // Read to the end, not to the exit: the orphaned sysctl outlives the shell that started it.
                let result = Locked(Data())
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.global().async { result.value = out.fileHandleForReading.readDataToEndOfFile(); done.signal() }
                if done.wait(timeout: .now() + 10) == .timedOut {
                    try? out.fileHandleForReading.close()
                    cont.resume(returning: Data())
                    return
                }
                p.waitUntilExit()
                cont.resume(returning: result.value)
            }
        }
    }
}

/// An XPC object handed between queues (libxpc objects are thread safe; Swift does not know it).
struct XPCBox: @unchecked Sendable {
    let object: xpc_object_t
    init(_ object: xpc_object_t) { self.object = object }
}

extension xpc_object_t {
    /// Nested dictionary lookup; nil when a level is missing.
    func path(_ keys: String...) -> xpc_object_t? {
        var cur: xpc_object_t? = self
        for k in keys {
            guard let c = cur, xpc_get_type(c) == XPC_TYPE_DICTIONARY else { return nil }
            cur = xpc_dictionary_get_value(c, k)
        }
        return cur
    }

    func string(_ key: String) -> String? {
        guard xpc_get_type(self) == XPC_TYPE_DICTIONARY, let p = xpc_dictionary_get_string(self, key) else { return nil }
        return String(cString: p)
    }
}

/// A value behind a lock.
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
    func withValue<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&v) } }
}

/// A result that arrives once from a callback, or a timeout first: whichever comes first wins, the rest is ignored.
final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var waiter: CheckedContinuation<T, Error>?

    func succeed(_ v: T) { finish(.success(v)) }
    func fail(_ e: Error) { finish(.failure(e)) }

    private func finish(_ r: Result<T, Error>) {
        let w: CheckedContinuation<T, Error>? = lock.withLock {
            guard result == nil else { return nil }
            result = r
            defer { waiter = nil }
            return waiter
        }
        w?.resume(with: r)
    }

    func wait(timeout: Double, timeoutError: Error) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            let done: Result<T, Error>? = lock.withLock {
                if let result { return result }
                waiter = cont
                return nil
            }
            if let done { cont.resume(with: done); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.fail(timeoutError) }
        }
    }
}
