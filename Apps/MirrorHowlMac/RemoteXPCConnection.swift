import Foundation
import Network
import MirrorHowlKit

/// The connection is gone or did not answer in time: fast touch reopens the tunnel and tries again.
struct RemoteXPCLinkError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One RemoteXPC connection to a device service over the CoreDevice tunnel: TCP (no Nagle delay) carrying HTTP/2 with
/// XPC messages, framed by MirrorHowlKit's RemoteXPCStream. All state lives on one serial queue, where Network.framework
/// calls back too, so sends leave in the order they were made.
final class RemoteXPCConnection: @unchecked Sendable {
    let name: String
    private let conn: NWConnection
    private let queue: DispatchQueue
    private var stream = RemoteXPCStream()
    private var inbox: [XPCValue] = []
    private var messageWaiters: [(id: Int, cont: CheckedContinuation<XPCValue, Error>)] = []
    private var windowWaiters: [() -> Void] = []
    private var settledWaiter: CheckedContinuation<Void, Error>?
    private var closedError: Error?
    private var nextWaiter = 0

    init(host: String, port: Int, name: String) {
        self.name = name
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 3
        conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(clamping: port)) ?? .any,
                            using: NWParameters(tls: nil, tcp: tcp))
        queue = DispatchQueue(label: "mirrorhowl.remotexpc.\(name)", qos: .userInteractive)
    }

    var isClosed: Bool { queue.sync { closedError != nil } }

    /// Connects and runs the HTTP/2 opening; returns once the device's SETTINGS arrive (3 s at most).
    func open() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                settledWaiter = cont
                conn.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.write(self.stream.openingBytes())
                        self.readNext()
                    case .failed(let e): self.fail(RemoteXPCLinkError("\(self.name): \(e.localizedDescription)"))
                    case .waiting(let e): self.fail(RemoteXPCLinkError("\(self.name) is unreachable: \(e.localizedDescription)"))
                    case .cancelled: self.fail(RemoteXPCLinkError("\(self.name) closed."))
                    default: break
                    }
                }
                conn.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 3) { [weak self] in
                    guard let self, self.settledWaiter != nil else { return }
                    self.fail(RemoteXPCLinkError("\(self.name) did not answer the RemoteXPC handshake."))
                }
            }
        }
    }

    /// Sends one message once the device's flow-control window has room (2 s at most).
    func send(_ body: XPCValue, wantingReply: Bool = false) async throws {
        let size = RemoteXPCStream.requestSize(body, wantingReply: wantingReply)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                // Sent, failed or timed out: whichever happens first answers the caller.
                let done = Locked(false)
                func attempt() {
                    guard !done.value else { return }
                    if let closedError { done.value = true; cont.resume(throwing: closedError); return }
                    guard stream.canSend(size) else { windowWaiters.append(attempt); return }
                    done.value = true
                    conn.send(content: stream.requestBytes(body, wantingReply: wantingReply), completion: .contentProcessed { [weak self] error in
                        if let error {
                            let e = RemoteXPCLinkError("\(self?.name ?? "connection"): \(error.localizedDescription)")
                            self?.fail(e)
                            cont.resume(throwing: e)
                        } else {
                            cont.resume()
                        }
                    })
                }
                attempt()
                queue.asyncAfter(deadline: .now() + 2) { [self] in
                    guard !done.value else { return }
                    done.value = true
                    cont.resume(throwing: RemoteXPCLinkError("\(name) gave no flow-control window for 2 s."))
                }
            }
        }
    }

    /// The next message the device sends (non-empty dictionaries only).
    func nextMessage(timeout: Double) async throws -> XPCValue {
        try await withCheckedThrowingContinuation { cont in
            queue.async { [self] in
                if !inbox.isEmpty { cont.resume(returning: inbox.removeFirst()); return }
                if let closedError { cont.resume(throwing: closedError); return }
                nextWaiter += 1
                let id = nextWaiter
                messageWaiters.append((id, cont))
                queue.asyncAfter(deadline: .now() + timeout) { [self] in
                    guard let i = messageWaiters.firstIndex(where: { $0.id == id }) else { return }
                    messageWaiters.remove(at: i).cont.resume(throwing: RemoteXPCLinkError("\(name) did not answer in \(Int(timeout * 1000)) ms."))
                }
            }
        }
    }

    /// A request and its answer. Answers come in order, and each connection here has one requester at a time.
    func request(_ body: XPCValue, timeout: Double) async throws -> XPCValue {
        try await send(body, wantingReply: true)
        return try await nextMessage(timeout: timeout)
    }

    func close() {
        queue.async { [self] in
            fail(RemoteXPCLinkError("\(name) closed."))
            conn.cancel()
        }
    }

    // MARK: On the queue

    private func write(_ data: Data) {
        guard !data.isEmpty else { return }
        conn.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error, let self { self.fail(RemoteXPCLinkError("\(self.name): \(error.localizedDescription)")) }
        })
    }

    private func readNext() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                do {
                    let r = try self.stream.receive(data)
                    self.write(r.reply)
                    if r.settled { self.settledWaiter?.resume(); self.settledWaiter = nil }
                    for m in r.messages {
                        if self.messageWaiters.isEmpty { self.inbox.append(m) } else { self.messageWaiters.removeFirst().cont.resume(returning: m) }
                    }
                    if r.windowOpened {
                        let waiting = self.windowWaiters
                        self.windowWaiters.removeAll()
                        waiting.forEach { $0() }
                    }
                } catch {
                    self.fail(RemoteXPCLinkError("\(self.name): \(error)"))
                    self.conn.cancel()
                    return
                }
            }
            if let error { self.fail(RemoteXPCLinkError("\(self.name): \(error.localizedDescription)")); return }
            if isComplete { self.fail(RemoteXPCLinkError("The device closed \(self.name).")); return }
            self.readNext()
        }
    }

    /// Ends the connection for every waiter, once.
    private func fail(_ error: Error) {
        guard closedError == nil else { return }
        closedError = error
        settledWaiter?.resume(throwing: error)
        settledWaiter = nil
        let waiting = messageWaiters
        messageWaiters.removeAll()
        waiting.forEach { $0.cont.resume(throwing: error) }
        let blocked = windowWaiters
        windowWaiters.removeAll()
        blocked.forEach { $0() }
    }
}
