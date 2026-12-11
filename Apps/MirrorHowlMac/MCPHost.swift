import Foundation
import Observation
import MirrorHowlKit

/// Runs the MCP server (Streamable HTTP, JSON responses) on 127.0.0.1 so agents on this Mac can drive the iPad.
@MainActor
@Observable
final class MCPHost {
    private(set) var token: String
    var port: UInt16 {
        didSet { UserDefaults.standard.set(Int(port), forKey: "mcpPort") }
    }
    private(set) var isRunning = false
    private(set) var errorMessage: String?
    private(set) var lastClient: String?
    private(set) var lastTool: String?
    private(set) var lastActivity: Date?

    /// The AI tools that Settings, Agent connects with one click.
    let clients = AgentConnections()

    @ObservationIgnored private var http: HTTPServer?
    @ObservationIgnored private var hub: (any DeviceHub)?

    init() {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: "mcpToken"), saved.count >= 32 {
            token = saved
        } else {
            let fresh = Pairing.makeToken()
            defaults.set(fresh, forKey: "mcpToken")
            token = fresh
        }
        let savedPort = defaults.integer(forKey: "mcpPort")
        port = savedPort > 0 && savedPort < 65536 ? UInt16(savedPort) : MirrorProtocol.defaultMCPPort
    }

    var endpoint: String { "http://127.0.0.1:\(port)/mcp" }

    /// For clients that only speak stdio.
    var stdioCommand: String {
        "claude mcp add mirror-howl -e MIRROR_HOWL_URL=\(endpoint) -e MIRROR_HOWL_TOKEN=\(token) -- node /path/to/mirror-howl/mcp/mirror-howl-mcp.mjs"
    }

    /// Called on the main actor with each tool name an agent calls.
    @ObservationIgnored var onToolCall: (@MainActor (String) -> Void)?

    func start(hub: any DeviceHub) {
        self.hub = hub
        http?.stop()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let server = MCPServer(
            name: "mirror-howl", title: "Mirror Howl (iPhone and iPad)", version: version,
            instructions: AgentToolbox.instructions, token: token, provider: AgentToolbox(hub: hub),
            onClientConnected: { [weak self] name in Task { @MainActor in self?.lastClient = name ?? "An MCP client"; self?.lastActivity = Date() } },
            onToolCall: { [weak self] tool in Task { @MainActor in self?.lastTool = tool; self?.lastActivity = Date(); self?.onToolCall?(tool) } })
        let http = HTTPServer(host: "127.0.0.1", port: port) { await server.handle($0) }
        do {
            try http.start()
            self.http = http
            isRunning = true
            errorMessage = nil
        } catch {
            isRunning = false
            errorMessage = "Port \(port) is in use by another app. Pick another port."
        }
    }

    func restart() {
        guard let hub else { return }
        start(hub: hub)
    }

    func regenerateToken() {
        let oldToken = token
        token = Pairing.makeToken()
        UserDefaults.standard.set(token, forKey: "mcpToken")
        restart()
        // Tools connected with the old token get the new one, so they keep working.
        clients.serverChanged(oldURL: endpoint, oldToken: oldToken, url: endpoint, token: token)
    }
}
