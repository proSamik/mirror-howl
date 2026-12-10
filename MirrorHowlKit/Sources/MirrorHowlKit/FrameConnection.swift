import Foundation
import Network

/// A short framed TCP connection for pairing by approval: the Mac connects to a device's `_mirrorhowl-dev._tcp`
/// advert and the device accepts it. Frames in and out, callbacks on one private queue. (The long-lived connections
/// have their own classes: they add pings, UDP and path changes, which an invite does not need.)
public final class FrameConnection: @unchecked Sendable {
    public let connection: NWConnection
    private let queue = DispatchQueue(label: "mirrorhowl.frames")
    private var parser = FrameParser() // only on `queue`
    private let lock = NSLock()
    private var closed = false

    /// Set these before `start`.
    public var onReady: (@Sendable () -> Void)?
    public var onFrame: (@Sendable (Frame) -> Void)?
    /// Called once, when the connection ends for any reason.
    public var onClose: (@Sendable () -> Void)?

    public init(_ connection: NWConnection) { self.connection = connection }

    /// An outgoing connection that may use peer-to-peer Wi-Fi, like the device's own connections.
    public convenience init(to endpoint: NWEndpoint) {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        self.init(NWConnection(to: endpoint, using: params))
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.onReady?()
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                guard let frames = try? self.parser.append(data) else { self.close(); return }
                frames.forEach { self.onFrame?($0) }
            }
            if isComplete || error != nil { self.close(); return }
            self.receive()
        }
    }

    public func send(_ frame: Frame) {
        connection.send(content: frame.encoded(), completion: .contentProcessed { _ in })
    }

    /// Sends the frame, then closes once the network took it.
    public func sendAndClose(_ frame: Frame) {
        connection.send(content: frame.encoded(), completion: .contentProcessed { [weak self] _ in self?.close() })
    }

    public func close() { connection.cancel() }

    private func finish() {
        let first = lock.withLock { () -> Bool in defer { closed = true }; return !closed }
        if first { onClose?() }
    }
}
