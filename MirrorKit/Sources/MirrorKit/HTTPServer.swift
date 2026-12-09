import Foundation
import Network

public struct HTTPRequest: Sendable {
    public let method: String
    public let path: String
    public let query: [String: String]
    /// Header names are lower case.
    public let headers: [String: String]
    public let body: Data

    public init(method: String, path: String, query: [String: String] = [:], headers: [String: String] = [:], body: Data = Data()) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    public static func json(_ value: JSONValue, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: value.encoded())
    }

    public static func error(_ message: String, status: Int) -> HTTPResponse {
        .json(["error": .string(message)], status: status)
    }

    /// The full HTTP/1.1 response bytes.
    public func serialized() -> Data {
        var text = "HTTP/1.1 \(status) \(Self.reason(status))\r\nConnection: close\r\n"
        for (k, v) in headers.sorted(by: { $0.key < $1.key }) { text += "\(k): \(v)\r\n" }
        text += "Content-Length: \(body.count)\r\n\r\n"
        var out = Data(text.utf8)
        out.append(body)
        return out
    }

    static func reason(_ status: Int) -> String {
        [200: "OK", 202: "Accepted", 204: "No Content", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
         404: "Not Found", 405: "Method Not Allowed", 413: "Payload Too Large", 500: "Internal Server Error"][status] ?? "OK"
    }
}

/// Parses one HTTP/1.1 request from a buffer. Pure, so it can be tested without sockets.
public enum HTTPRequestParser {
    public enum Result: Sendable {
        case incomplete
        case complete(HTTPRequest)
        case tooLarge
    }

    public static func parse(_ buffer: Data, maxBodySize: Int = 8 * 1024 * 1024) -> Result {
        guard let headEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > 64 * 1024 ? .tooLarge : .incomplete
        }
        let head = String(decoding: buffer[buffer.startIndex..<headEnd.lowerBound], as: UTF8.self)
        let lines = head.components(separatedBy: "\r\n")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        guard length <= maxBodySize else { return .tooLarge }
        let bodyStart = headEnd.upperBound
        guard buffer.endIndex - bodyStart >= length else { return .incomplete }
        let body = Data(buffer[bodyStart..<(bodyStart + length)])
        let parts = (lines.first ?? "").split(separator: " ")
        let target = parts.count > 1 ? String(parts[1]) : "/"
        let comps = URLComponents(string: "http://x" + target)
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return .complete(HTTPRequest(method: parts.first.map(String.init) ?? "GET", path: comps?.path ?? "/",
                                     query: query, headers: headers, body: body))
    }
}

/// Minimal HTTP/1.1 server on Network.framework: one request per connection, bodies by Content-Length.
/// Binds to 127.0.0.1 unless told otherwise, so only programs on this Mac can reach it.
public final class HTTPServer: @unchecked Sendable {
    public let host: String
    private let requestedPort: UInt16
    private let handler: @Sendable (HTTPRequest) async -> HTTPResponse
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "devicemirroring.http-server")

    /// The port actually bound (useful when 0 was requested).
    public private(set) var port: UInt16 = 0

    public init(host: String = "127.0.0.1", port: UInt16, handler: @escaping @Sendable (HTTPRequest) async -> HTTPResponse) {
        self.host = host
        self.requestedPort = port
        self.handler = handler
    }

    public func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort = NWEndpoint.Port(rawValue: requestedPort) ?? .any
        let listener: NWListener
        if host == "0.0.0.0" {
            listener = try NWListener(using: params, on: nwPort)
        } else {
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: nwPort)
            listener = try NWListener(using: params)
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: self.queue)
            self.receive(connection, buffer: Data())
        }
        // Wait for the bind result: a port that is already taken fails asynchronously.
        let semaphore = DispatchSemaphore(value: 0)
        let outcome = OutcomeBox()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: outcome.ok = true; semaphore.signal()
            case .failed(let error): outcome.error = error; semaphore.signal()
            default: break
            }
        }
        listener.start(queue: queue)
        if semaphore.wait(timeout: .now() + 3) == .timedOut || !outcome.ok {
            listener.cancel()
            throw outcome.error ?? NWError.posix(.EADDRINUSE)
        }
        listener.stateUpdateHandler = nil
        port = listener.port?.rawValue ?? requestedPort
        self.listener = listener
    }

    private final class OutcomeBox: @unchecked Sendable { var ok = false; var error: NWError? }

    public func stop() { listener?.cancel(); listener = nil }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch HTTPRequestParser.parse(buffer) {
            case .tooLarge:
                self.send(.error("Request too large", status: 413), on: connection)
            case .incomplete:
                if isComplete || error != nil { connection.cancel() } else { self.receive(connection, buffer: buffer) }
            case .complete(let request):
                let handler = self.handler
                Task {
                    let response = await handler(request)
                    self.send(response, on: connection)
                }
            }
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection) {
        connection.send(content: response.serialized(), completion: .contentProcessed { _ in connection.cancel() })
    }
}
