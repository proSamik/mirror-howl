import Foundation

/// One tool as listed by `tools/list`.
public struct MCPTool: Sendable, Equatable {
    public var name: String
    public var description: String
    public var inputSchema: JSONValue

    public init(name: String, description: String, inputSchema: JSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }

    var listing: JSONValue { ["name": .string(name), "description": .string(description), "inputSchema": inputSchema] }
}

/// What a tool returns: text and image blocks.
public struct ToolResult: Sendable, Equatable {
    public enum Content: Sendable, Equatable {
        case text(String)
        case image(Data, mimeType: String)
    }

    public var content: [Content]
    public var isError: Bool

    public init(_ content: [Content], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    public static func text(_ s: String) -> ToolResult { ToolResult([.text(s)]) }
    public static func error(_ s: String) -> ToolResult { ToolResult([.text(s)], isError: true) }

    var json: JSONValue {
        let items: [JSONValue] = content.map {
            switch $0 {
            case .text(let t): return ["type": "text", "text": .string(t)]
            case .image(let d, let mime): return ["type": "image", "data": .string(d.base64EncodedString()), "mimeType": .string(mime)]
            }
        }
        return ["content": .array(items), "isError": .bool(isError)]
    }
}

/// Supplies the tools. The Mac app's `AgentToolbox` is the real one; tests use fakes.
public protocol MCPToolProvider: Sendable {
    var tools: [MCPTool] { get }
    func call(_ name: String, arguments: [String: JSONValue]) async -> ToolResult
}

/// MCP over Streamable HTTP with plain JSON responses (no server-sent stream), JSON-RPC 2.0 handled by hand.
///
///     POST http://127.0.0.1:48300/mcp
///     Authorization: Bearer <token>
///
/// Same design as the Subclip iPhone editor's built-in server: `initialize` echoes the client's protocolVersion,
/// notifications get 202, batches are answered as arrays, DELETE ends a session (there is no session state).
public struct MCPServer: Sendable {
    public var name: String
    public var title: String
    public var version: String
    public var instructions: String
    public var token: String
    public var provider: any MCPToolProvider
    /// Called with the client's name on `initialize` ("Claude Code").
    public var onClientConnected: (@Sendable (String?) -> Void)?
    /// Called with each tool name before it runs.
    public var onToolCall: (@Sendable (String) -> Void)?

    public static let fallbackProtocolVersion = "2025-06-18"

    public init(name: String, title: String, version: String, instructions: String, token: String, provider: any MCPToolProvider,
                onClientConnected: (@Sendable (String?) -> Void)? = nil, onToolCall: (@Sendable (String) -> Void)? = nil) {
        self.name = name
        self.title = title
        self.version = version
        self.instructions = instructions
        self.token = token
        self.provider = provider
        self.onClientConnected = onClientConnected
        self.onToolCall = onToolCall
    }

    /// Entry point for the HTTP server: checks the path and token, then handles MCP.
    public func handle(_ r: HTTPRequest) async -> HTTPResponse {
        guard r.path == "/mcp" || r.path == "/mcp/" else {
            return .error("Not found. The MCP endpoint is /mcp.", status: 404)
        }
        guard let auth = r.headers["authorization"], Pairing.constantTimeEquals(auth, "Bearer \(token)") else {
            return .error("Missing or wrong token. Copy it from Device Mirroring on the Mac (Agent panel).", status: 401)
        }
        switch r.method {
        case "POST": break
        case "DELETE": return HTTPResponse(status: 200)
        default: return HTTPResponse(status: 405, headers: ["Allow": "POST, DELETE"]) // no server-sent stream
        }
        guard let parsed = try? JSONValue.decode(r.body) else { return .json(Self.rpcError(nil, -32700, "Parse error")) }
        if let batch = parsed.arrayValue {
            var out: [JSONValue] = []
            for m in batch { if let reply = await rpc(m) { out.append(reply) } }
            return out.isEmpty ? HTTPResponse(status: 202) : .json(.array(out))
        }
        guard parsed.objectValue != nil else { return .json(Self.rpcError(nil, -32600, "Invalid request")) }
        guard let reply = await rpc(parsed) else { return HTTPResponse(status: 202) }
        return .json(reply)
    }

    static func rpcError(_ id: JSONValue?, _ code: Int, _ message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id ?? .null, "error": ["code": .int(code), "message": .string(message)]]
    }

    /// One JSON-RPC message; nil for notifications and for responses sent to us.
    public func rpc(_ m: JSONValue) async -> JSONValue? {
        guard let method = m["method"]?.stringValue else { return nil }
        guard let id = m["id"], !id.isNull else { return nil } // notification (e.g. notifications/initialized)
        let params = m["params"]?.objectValue ?? [:]
        func ok(_ result: JSONValue) -> JSONValue { ["jsonrpc": "2.0", "id": id, "result": result] }

        switch method {
        case "initialize":
            let info = params["clientInfo"]
            onClientConnected?(info?["title"]?.stringValue ?? info?["name"]?.stringValue)
            let version = params["protocolVersion"]?.stringValue ?? Self.fallbackProtocolVersion
            return ok([
                "protocolVersion": .string(version),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": .string(name), "title": .string(title), "version": .string(self.version)],
                "instructions": .string(instructions),
            ])
        case "ping":
            return ok([:])
        case "tools/list":
            return ok(["tools": .array(provider.tools.map(\.listing))])
        case "tools/call":
            guard let toolName = params["name"]?.stringValue else { return Self.rpcError(id, -32602, "Missing tool name") }
            guard provider.tools.contains(where: { $0.name == toolName }) else {
                return ok(ToolResult.error("Unknown tool \(toolName). Call tools/list to see the tools.").json)
            }
            onToolCall?(toolName)
            let result = await provider.call(toolName, arguments: params["arguments"]?.objectValue ?? [:])
            return ok(result.json)
        default:
            return Self.rpcError(id, -32601, "Method not found: \(method)")
        }
    }
}
