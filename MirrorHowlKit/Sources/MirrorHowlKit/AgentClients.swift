#if os(macOS)
import Foundation

/// AI tools that Settings, Agent can connect to the MCP server with one click.
public enum AgentClient: String, CaseIterable, Identifiable, Sendable {
    case claudeCode, codex, claudeDesktop, cursor, vscode

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .claudeDesktop: return "Claude Desktop"
        case .cursor: return "Cursor"
        case .vscode: return "VS Code"
        }
    }

    /// Where the entry is kept, for the manual setup text.
    public var configLabel: String {
        switch self {
        case .claudeCode: return "Terminal"
        case .codex: return "~/.codex/config.toml"
        case .claudeDesktop: return "~/Library/Application Support/Claude/claude_desktop_config.json"
        case .cursor: return "~/.cursor/mcp.json"
        case .vscode: return "~/.copilot/mcp-config.json"
        }
    }

    /// What to do in the tool after connecting.
    public var afterConnect: String {
        switch self {
        case .claudeCode: return "Start a new Claude Code session; /mcp lists mirror-howl."
        case .codex: return "Start a new Codex session; /mcp lists mirror-howl."
        case .claudeDesktop: return "Quit Claude Desktop and open it again to load the connection."
        case .cursor: return "Cursor picks it up in Settings, MCP; turn mirror-howl on there if it is off."
        case .vscode: return "VS Code reads it from your Copilot settings (Copilot Global). Open the Command Palette, MCP: List Servers, and start mirror-howl."
        }
    }
}

/// What Settings shows for one tool.
public struct AgentClientStatus: Sendable, Equatable {
    public var client: AgentClient
    /// The tool (app, CLI or its config folder) was found on this Mac.
    public var installed: Bool
    /// An entry for this Mac's server exists (by name or by its local address).
    public var connected: Bool
    /// The entry has the current token (false while connected: the token changed and the entry needs an update).
    public var current: Bool
    /// Names of the entries found (more than one: duplicates, which Connect cleans up).
    public var entries: [String]
    public var configPath: String
    /// Claude Desktop starts the bridge with npx: true when Node.js was not found.
    public var needsNode = false
    /// Connect is possible (Claude Code needs its CLI).
    public var canConnect = true
    /// The config could not be read; nothing is written to it.
    public var error: String?
}

public struct AgentClientTest: Sendable, Equatable {
    public var ok: Bool
    public var message: String
}

/// The outside world the connector touches: the home folder, apps, command line tools. Tests use a temporary home.
public struct AgentClientEnvironment: Sendable {
    public struct CommandResult: Sendable {
        public var status: Int32
        public var output: String
        public init(status: Int32, output: String) { self.status = status; self.output = output }
    }

    public var home: URL
    public var variables: [String: String]
    /// Folders searched for apps (Claude.app, Cursor.app...).
    public var applicationFolders: [URL]
    /// Full path of a command line tool, or nil.
    public var findTool: @Sendable (String) -> String?
    /// Runs a tool and waits (30 s at most).
    public var run: @Sendable (String, [String]) throws -> CommandResult
    /// POSTs JSON-RPC to the server: (HTTP status, body). Used by Test.
    public var post: @Sendable (URL, String?, Data) async throws -> (Int, Data)

    public init(home: URL, variables: [String: String] = [:], applicationFolders: [URL] = [],
                findTool: @escaping @Sendable (String) -> String? = { _ in nil },
                run: @escaping @Sendable (String, [String]) throws -> CommandResult = { _, _ in CommandResult(status: 127, output: "") },
                post: @escaping @Sendable (URL, String?, Data) async throws -> (Int, Data) = AgentClientEnvironment.httpPost) {
        self.home = home
        self.variables = variables
        self.applicationFolders = applicationFolders
        self.findTool = findTool
        self.run = run
        self.post = post
    }

    /// This Mac: the real home folder, the login shell's PATH (apps opened from the Finder lack it), /Applications.
    /// Cheap to make: the login shell is only asked (once) when a tool is first looked up or run, off the main thread.
    public static func live() -> AgentClientEnvironment {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return AgentClientEnvironment(
            home: home, variables: ProcessInfo.processInfo.environment,
            applicationFolders: [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")],
            findTool: { name in
                for dir in LoginPath.shared.searchFolders where !dir.isEmpty {
                    let candidate = (dir as NSString).appendingPathComponent(name)
                    if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
                }
                return nil
            },
            run: { tool, args in try runTool(tool, args, path: LoginPath.shared.searchFolders.joined(separator: ":")) })
    }

    public static let httpPost: @Sendable (URL, String?, Data) async throws -> (Int, Data) = { url, authorization, body in
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        request.httpBody = body
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    static func runTool(_ tool: String, _ args: [String], path: String) throws -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path // node-based tools (claude) need node on the PATH
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        nonisolated(unsafe) var data = Data()
        let read = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { data = pipe.fileHandleForReading.readDataToEndOfFile(); read.signal() }
        if done.wait(timeout: .now() + 30) == .timedOut {
            process.terminate()
            throw HubError("\((tool as NSString).lastPathComponent) did not finish in 30 s.")
        }
        _ = read.wait(timeout: .now() + 2)
        return CommandResult(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}

/// The login shell's PATH, asked once.
final class LoginPath: @unchecked Sendable {
    static let shared = LoginPath()
    private let lock = NSLock()
    private var cached: String?

    var value: String {
        lock.withLock {
            if let cached { return cached }
            let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
            let found = (try? AgentClientEnvironment.runTool(shell, ["-lc", "printf %s \"$PATH\""], path: "/usr/bin:/bin"))
                .flatMap { $0.status == 0 ? $0.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
            let value = (found?.isEmpty == false ? found : nil) ?? ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
            cached = value
            return value
        }
    }

    /// The login PATH, then the usual places for CLI tools that a PATH set up later may miss.
    var searchFolders: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var seen = Set<String>()
        return (value.split(separator: ":").map(String.init) + [
            home.appendingPathComponent(".local/bin").path, home.appendingPathComponent(".claude/local").path,
            home.appendingPathComponent(".npm-global/bin").path, "/opt/homebrew/bin", "/usr/local/bin",
        ]).filter { seen.insert($0).inserted }
    }
}

/// Connects, removes and tests this Mac's MCP server in the AI tools' own config files. An entry counts as ours when it
/// has one of our names or points at this server's local address, so an entry made by hand under another name is
/// updated, never duplicated. Other servers and settings in those files are kept as they are; the file is backed up
/// (`<file>.mirror-howl-backup`) and replaced atomically. A file that cannot be read (comments, broken JSON) is never
/// written.
public struct AgentConnector: Sendable {
    public static let serverName = "mirror-howl"
    public static let knownNames = ["mirror-howl", "mirror_howl", "mirrorhowl"]
    static let desktopAuthVariable = "MIRROR_HOWL_AUTH"

    public var environment: AgentClientEnvironment
    public var url: String
    public var token: String

    public init(environment: AgentClientEnvironment, url: String, token: String) {
        self.environment = environment
        self.url = url
        self.token = token
    }

    var authorization: String { "Bearer \(token)" }

    // MARK: Paths

    public func configURL(_ client: AgentClient) -> URL {
        let home = environment.home
        switch client {
        case .claudeCode: return home.appendingPathComponent(".claude.json")
        case .codex:
            let codexHome = environment.variables["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".codex")
            return codexHome.appendingPathComponent("config.toml")
        case .claudeDesktop: return home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
        case .cursor: return home.appendingPathComponent(".cursor/mcp.json")
        case .vscode:
            // VS Code's MCP configuration reference: new configurations go to Copilot Global, the file Copilot CLI and
            // VS Code share; the profile `mcp.json` (and `.vscode/mcp.json`) are deprecated.
            let copilotHome = environment.variables["COPILOT_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".copilot")
            return copilotHome.appendingPathComponent("mcp-config.json")
        }
    }

    /// An older place the tool still reads, with its servers key: entries there are found, moved by Connect and taken out
    /// by Remove. VS Code's user profile `mcp.json` (top-level `servers`), deprecated by VS Code.
    public func legacyConfig(_ client: AgentClient) -> (url: URL, key: String)? {
        guard client == .vscode else { return nil }
        return (environment.home.appendingPathComponent("Library/Application Support/Code/User/mcp.json"), "servers")
    }

    /// The JSON key that holds the servers.
    static func serversKey(_ client: AgentClient) -> String { "mcpServers" }

    /// Our entry for a JSON config.
    func entry(_ client: AgentClient, npx: String = "npx") -> ConfigJSON {
        let headers = ConfigJSON.object([("Authorization", .string(authorization))])
        switch client {
        case .vscode: return .object([("type", .string("http")), ("url", .string(url)), ("headers", headers), ("tools", .array([.string("*")]))])
        case .claudeDesktop:
            // Claude Desktop starts local servers as commands (stdio) only: the mcp-remote bridge forwards to this
            // server. The header goes through a variable, with no space after the colon, as mcp-remote documents.
            return .object([
                ("command", .string(npx)),
                ("args", .array(["-y", "mcp-remote", url, "--header", "Authorization:${\(Self.desktopAuthVariable)}"].map(ConfigJSON.string))),
                ("env", .object([(Self.desktopAuthVariable, .string(authorization))])),
            ])
        default: return .object([("url", .string(url)), ("headers", headers)])
        }
    }

    /// The setup to copy by hand (with the token).
    public func manualSetup(_ client: AgentClient) -> String {
        switch client {
        case .claudeCode:
            return "claude mcp add --transport http --scope user \(Self.serverName) \(url) --header \"Authorization: \(authorization)\""
        case .codex:
            return tomlBlock(Self.serverName).trimmingCharacters(in: .newlines)
        default:
            let key = Self.serversKey(client)
            return ConfigJSON.object([(key, .object([(Self.serverName, entry(client))]))]).pretty().trimmingCharacters(in: .newlines)
        }
    }

    /// Text that points at this server (any loopback spelling, this port).
    func pointsHere(_ text: String) -> Bool {
        guard let port = URL(string: url)?.port else { return false }
        return ["127.0.0.1:\(port)/mcp", "localhost:\(port)/mcp", "[::1]:\(port)/mcp"].contains { text.contains($0) }
    }

    func ours(name: String, text: String) -> Bool { Self.knownNames.contains(name) || pointsHere(text) }

    // MARK: Status

    public func status(_ client: AgentClient) -> AgentClientStatus {
        let path = configURL(client)
        var status = AgentClientStatus(client: client, installed: installed(client), connected: false, current: false, entries: [],
                                       configPath: path.path)
        do {
            switch client {
            case .codex:
                let servers = TOMLServers.parse(try readText(path) ?? "").filter { ours(name: $0.name, text: $0.text) }
                status.entries = servers.map(\.name)
                status.current = servers.contains { $0.text.contains(token) }
            case .claudeCode:
                status.canConnect = environment.findTool("claude") != nil
                let config = try readJSON(path) ?? .object([])
                let servers = config[Self.serversKey(client)]?.objectPairs ?? []
                let mine = servers.filter { ours(name: $0.0, text: $0.1.compact()) }
                status.entries = mine.map(\.0)
                status.current = mine.contains { $0.1.compact().contains(token) }
            default:
                let config = try readJSON(path) ?? .object([])
                let mine = (config[Self.serversKey(client)]?.objectPairs ?? []).filter { ours(name: $0.0, text: $0.1.compact()) }
                status.entries = mine.map(\.0)
                status.current = mine.contains { $0.1.compact().contains(token) }
                // An entry only in the old place counts as connected but not current: Connect moves it.
                if let legacy = legacyConfig(client), let old = try? readJSON(legacy.url) {
                    let oldMine = (old[legacy.key]?.objectPairs ?? []).filter { ours(name: $0.0, text: $0.1.compact()) }
                    status.entries += oldMine.map(\.0)
                    if !oldMine.isEmpty { status.current = false }
                }
                if client == .claudeDesktop { status.needsNode = environment.findTool("npx") == nil }
            }
        } catch {
            status.error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            status.canConnect = false
        }
        status.connected = !status.entries.isEmpty
        if status.connected { status.installed = true }
        return status
    }

    func installed(_ client: AgentClient) -> Bool {
        let fm = FileManager.default
        func app(_ name: String) -> Bool { environment.applicationFolders.contains { fm.fileExists(atPath: $0.appendingPathComponent(name).path) } }
        func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
        switch client {
        case .claudeCode: return environment.findTool("claude") != nil
        case .codex: return environment.findTool("codex") != nil || app("Codex.app") || exists(configURL(client).deletingLastPathComponent())
        case .claudeDesktop: return app("Claude.app") || exists(configURL(client).deletingLastPathComponent())
        case .cursor: return app("Cursor.app") || exists(configURL(client).deletingLastPathComponent())
        case .vscode:
            return app("Visual Studio Code.app") || exists(environment.home.appendingPathComponent("Library/Application Support/Code"))
        }
    }

    // MARK: Connect and remove

    /// Adds our entry, or updates it (a new token or port). The first matching entry keeps its name; duplicates go.
    @discardableResult
    public func connect(_ client: AgentClient) throws -> AgentClientStatus {
        let path = configURL(client)
        switch client {
        case .claudeCode:
            guard let claude = environment.findTool("claude") else {
                throw HubError("Claude Code is not installed on this Mac. Install it, then click Connect again.")
            }
            // The CLI owns ~/.claude.json: remove our user-scope entries with it, then add one.
            for name in status(client).entries { _ = try? environment.run(claude, ["mcp", "remove", name, "--scope", "user"]) }
            let result = try environment.run(claude, ["mcp", "add", "--transport", "http", "--scope", "user", Self.serverName, url,
                                                      "--header", "Authorization: \(authorization)"])
            guard result.status == 0 else { throw HubError("Claude Code could not add the server: \(Self.short(result.output))") }
        case .codex:
            let text = try readText(path)
            try write(connectedTOML(text ?? ""), to: path, existed: text != nil)
        default:
            let existing = try readJSON(path)
            var config = existing ?? .object([])
            let key = Self.serversKey(client)
            var servers = config[key] ?? .object([])
            if servers.objectPairs == nil { servers = .object([]) }
            let mine = (servers.objectPairs ?? []).filter { ours(name: $0.0, text: $0.1.compact()) }.map(\.0)
            for extra in mine.dropFirst() { servers.remove(extra) }
            servers.set(mine.first ?? Self.serverName, entry(client, npx: environment.findTool("npx") ?? "npx"))
            config.set(key, servers)
            try write(config.pretty(), to: path, existed: existing != nil)
            // Moved: take ours out of the old place (left as it is when it cannot be read, for example JSON with comments).
            if let legacy = legacyConfig(client) { _ = try? removeJSONEntries(at: legacy.url, key: legacy.key) }
        }
        return status(client)
    }

    /// Removes our entries from a JSON config; false when there were none (the file is then not touched). With
    /// `dropIfOnlyOurs` (the tool's current config, where Connect writes), a file left with nothing but an empty server
    /// list and no backup of the person's own earlier file is deleted, so Connect then Remove leaves no trace.
    @discardableResult
    func removeJSONEntries(at path: URL, key: String, dropIfOnlyOurs: Bool = false) throws -> Bool {
        guard var config = try readJSON(path), var servers = config[key], let pairs = servers.objectPairs else { return false }
        let mine = pairs.filter { ours(name: $0.0, text: $0.1.compact()) }.map(\.0)
        guard !mine.isEmpty else { return false }
        for name in mine { servers.remove(name) }
        config.set(key, servers)
        if dropIfOnlyOurs, config.objectPairs?.count == 1, servers.objectPairs?.isEmpty == true, !backupHoldsOtherSettings(path, key: key) {
            // Nothing but our entry was in the file, so Connect made it: take it away again, with any backup of it
            // (which holds the token), and the tool's folder is as it was before.
            let real = path.resolvingSymlinksInPath()
            try FileManager.default.removeItem(at: real)
            try? FileManager.default.removeItem(at: Self.backupURL(real))
            return true
        }
        try write(config.pretty(), to: path, existed: true)
        return true
    }

    static func backupURL(_ real: URL) -> URL { URL(fileURLWithPath: real.path + ".mirror-howl-backup") }

    /// True when the backup next to the file is the person's own earlier file (it has no entry of ours), which an
    /// empty file left after Remove then stands for; false with no backup or one Mirror Howl's own Connect made.
    func backupHoldsOtherSettings(_ path: URL, key: String) -> Bool {
        let backup = Self.backupURL(path.resolvingSymlinksInPath())
        guard FileManager.default.fileExists(atPath: backup.path) else { return false }
        guard let config = try? readJSON(backup) else { return true }
        return !(config[key]?.objectPairs ?? []).contains { ours(name: $0.0, text: $0.1.compact()) }
    }

    /// Removes every entry of ours and leaves the rest of the file as it was.
    @discardableResult
    public func remove(_ client: AgentClient) throws -> AgentClientStatus {
        let path = configURL(client)
        switch client {
        case .claudeCode:
            guard let claude = environment.findTool("claude") else { throw HubError("Claude Code is not installed on this Mac.") }
            for name in status(client).entries {
                let result = try environment.run(claude, ["mcp", "remove", name, "--scope", "user"])
                guard result.status == 0 else { throw HubError("Claude Code could not remove \(name): \(Self.short(result.output))") }
            }
        case .codex:
            guard let text = try readText(path) else { break }
            let next = removedTOML(text)
            if next != text { try write(next, to: path, existed: true) }
        default:
            try removeJSONEntries(at: path, key: Self.serversKey(client), dropIfOnlyOurs: true)
            if let legacy = legacyConfig(client) { _ = try? removeJSONEntries(at: legacy.url, key: legacy.key) }
        }
        return status(client)
    }

    // MARK: Test

    /// The URL and Authorization header the tool saved, read back from its config.
    public func savedConnection(_ client: AgentClient) -> (url: String, authorization: String?)? {
        let path = configURL(client)
        if client == .codex {
            guard let text = try? readText(path),
                  let server = TOMLServers.parse(text).first(where: { ours(name: $0.name, text: $0.text) }),
                  let saved = TOMLServers.stringValue(of: "url", in: server.text) else { return nil }
            return (saved, TOMLServers.stringValue(of: "Authorization", in: server.text))
        }
        func mine(_ url: URL, _ key: String) -> ConfigJSON? {
            guard let config = try? readJSON(url) else { return nil }
            return (config[key]?.objectPairs ?? []).first(where: { ours(name: $0.0, text: $0.1.compact()) })?.1
        }
        guard let e = mine(path, Self.serversKey(client)) ?? legacyConfig(client).flatMap({ mine($0.url, $0.key) }) else { return nil }
        if client == .claudeDesktop {
            let saved = e["args"]?.arrayValue?.compactMap(\.stringValue).first { $0.hasPrefix("http://") || $0.hasPrefix("https://") }
            let auth = e["env"]?.objectPairs?.compactMap { $0.1.stringValue }.first { $0.hasPrefix("Bearer ") }
            return saved.map { ($0, auth) }
        }
        let saved = e["url"]?.stringValue ?? e["serverUrl"]?.stringValue
        return saved.map { ($0, e["headers"]?["Authorization"]?.stringValue) }
    }

    /// A real MCP handshake (initialize, then tools/list) with what the tool saved.
    public func test(_ client: AgentClient) async -> AgentClientTest {
        guard let saved = savedConnection(client) else { return AgentClientTest(ok: false, message: "Not connected yet. Click Connect first.") }
        if client == .claudeDesktop, environment.findTool("npx") == nil {
            return AgentClientTest(ok: false, message: "Node.js is missing, so Claude Desktop cannot start the connection. Install Node.js, then test again.")
        }
        guard let target = URL(string: saved.url) else { return AgentClientTest(ok: false, message: "The saved address is not valid. Click Connect to fix it.") }
        func call(_ id: Int, _ method: String, _ params: String) async throws -> (Int, [String: Any]?) {
            let body = Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"\(method)\",\"params\":\(params)}".utf8)
            let (status, data) = try await environment.post(target, saved.authorization, body)
            return (status, try? JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        do {
            let (initStatus, initBody) = try await call(1, "initialize", #"{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"mirror-howl-connection-test","version":"1"}}"#)
            if initStatus == 401 || initStatus == 403 {
                return AgentClientTest(ok: false, message: "The saved token is old. Click Update to save the current one.")
            }
            guard initStatus == 200, initBody?["result"] != nil else {
                return AgentClientTest(ok: false, message: "Mirror Howl did not accept the connection (HTTP \(initStatus)).")
            }
            let (_, list) = try await call(2, "tools/list", "{}")
            let count = ((list?["result"] as? [String: Any])?["tools"] as? [Any])?.count
            return AgentClientTest(ok: true, message: count.map { "Works: \(client.name) can use \($0) Mirror Howl tools." } ?? "Works: Mirror Howl answered.")
        } catch {
            return AgentClientTest(ok: false, message: "Mirror Howl did not answer at \(saved.url). If the port changed, click Update.")
        }
    }

    // MARK: TOML (Codex)

    func tomlBlock(_ name: String) -> String {
        let key = name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" } ? name : ConfigJSON.quote(name)
        return "[mcp_servers.\(key)]\nurl = \(ConfigJSON.quote(url))\nhttp_headers = { Authorization = \(ConfigJSON.quote(authorization)) }\n"
    }

    func connectedTOML(_ text: String) -> String {
        let mine = TOMLServers.parse(text).filter { ours(name: $0.name, text: $0.text) }
        let name = mine.first?.name ?? Self.serverName
        let base = TOMLServers.tidy(TOMLServers.without(text, ranges: mine.flatMap(\.ranges))).trimmingCharacters(in: .whitespacesAndNewlines)
        return (base.isEmpty ? "" : base + "\n\n") + tomlBlock(name)
    }

    func removedTOML(_ text: String) -> String {
        let mine = TOMLServers.parse(text).filter { ours(name: $0.name, text: $0.text) }
        guard !mine.isEmpty else { return text }
        return TOMLServers.tidy(TOMLServers.without(text, ranges: mine.flatMap(\.ranges)))
    }

    // MARK: Files

    func readText(_ url: URL) throws -> String? {
        let real = url.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: real.path) else { return nil }
        guard let data = FileManager.default.contents(atPath: real.path) else {
            throw HubError("Mirror Howl could not read \(Self.tilde(url.path)), so it left it unchanged.")
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// nil when the file does not exist; an empty file is an empty object.
    func readJSON(_ url: URL) throws -> ConfigJSON? {
        guard let text = try readText(url) else { return nil }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .object([]) }
        guard let value = try? ConfigJSON.parse(text), value.objectPairs != nil else {
            throw HubError("\(Self.tilde(url.path)) has comments or is not valid JSON, so Mirror Howl left it unchanged. Add the entry by hand (below).")
        }
        return value
    }

    /// Backs up the old file, then replaces it atomically (a symlinked config is written where the link points), keeping
    /// its permissions; a new file is readable by you only.
    func write(_ text: String, to url: URL, existed: Bool) throws {
        let fm = FileManager.default
        let real = url.resolvingSymlinksInPath()
        try fm.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        var permissions = 0o600
        if existed {
            let backup = Self.backupURL(real)
            try? fm.removeItem(at: backup)
            try fm.copyItem(at: real, to: backup)
            if let p = (try? fm.attributesOfItem(atPath: real.path))?[.posixPermissions] as? Int { permissions = p }
        }
        try Data(text.utf8).write(to: real, options: .atomic)
        try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: real.path)
    }

    static func tilde(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    static func short(_ output: String) -> String {
        let line = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? "no details"
        return String(line.prefix(200))
    }
}

/// The `[mcp_servers.NAME]` tables of a Codex config.toml, with their sub-tables, as line ranges. Only these are
/// touched; every other line stays as written.
enum TOMLServers {
    struct Server { var name: String; var ranges: [Range<Int>]; var text: String }

    static func parse(_ text: String) -> [Server] {
        let lines = text.components(separatedBy: "\n")
        var headers: [(line: Int, name: String?)] = []
        for (i, line) in lines.enumerated() {
            if let header = tableHeader(line) { headers.append((i, serverName(header))) }
        }
        var order: [String] = []
        var byName: [String: Server] = [:]
        for (k, h) in headers.enumerated() {
            guard let name = h.name else { continue }
            let end = k + 1 < headers.count ? headers[k + 1].line : lines.count
            var s = byName[name] ?? Server(name: name, ranges: [], text: "")
            if byName[name] == nil { order.append(name) }
            s.ranges.append(h.line..<end)
            s.text += lines[h.line..<end].joined(separator: "\n") + "\n"
            byName[name] = s
        }
        return order.compactMap { byName[$0] }
    }

    /// `[table]` (not `[[array]]`), comments allowed after it.
    static func tableHeader(_ line: String) -> String? {
        var t = line.trimmingCharacters(in: .whitespaces)
        if let hash = t.firstIndex(of: "#"), !t[..<hash].contains("\"") { t = String(t[..<hash]).trimmingCharacters(in: .whitespaces) }
        guard t.hasPrefix("["), !t.hasPrefix("[["), t.hasSuffix("]") else { return nil }
        return String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
    }

    static func serverName(_ header: String) -> String? {
        guard header.hasPrefix("mcp_servers.") else { return nil }
        let rest = header.dropFirst("mcp_servers.".count)
        if let q = rest.first, q == "\"" || q == "'" {
            let body = rest.dropFirst()
            guard let close = body.firstIndex(of: q) else { return nil }
            return String(body[..<close])
        }
        let name = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        return name.isEmpty ? nil : String(name)
    }

    static func without(_ text: String, ranges: [Range<Int>]) -> [String] {
        let drop = Set(ranges.flatMap { Array($0) })
        return text.components(separatedBy: "\n").enumerated().filter { !drop.contains($0.offset) }.map(\.element)
    }

    /// No runs of blank lines, one newline at the end.
    static func tidy(_ lines: [String]) -> String {
        var out: [String] = []
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty, out.last?.trimmingCharacters(in: .whitespaces).isEmpty ?? false, out.count > 0 { continue }
            out.append(line)
        }
        let text = out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "" : text + "\n"
    }

    /// `key = "value"` in a table (also inside an inline table).
    static func stringValue(of key: String, in text: String) -> String? {
        let pattern = "\\b\(NSRegularExpression.escapedPattern(for: key))\\s*=\\s*\"((?:[^\"\\\\]|\\\\.)*)\""
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r]).replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
    }
}
#endif
