#if os(macOS)
import Foundation
import Testing
@testable import MirrorHowlKit

/// Every test works in its own temporary home folder: the real configs of this Mac are never read or written.
final class TempHome {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("agent-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }

    func write(_ path: String, _ text: String) throws {
        let file = url.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }
    func read(_ path: String) -> String? { try? String(contentsOf: url.appendingPathComponent(path), encoding: .utf8) }
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: url.appendingPathComponent(path).path) }
}

/// A fake `claude` CLI that keeps its servers in ~/.claude.json like the real one.
final class FakeClaude: @unchecked Sendable {
    let home: URL
    private let lock = NSLock()
    private var _calls: [[String]] = []
    var calls: [[String]] { lock.withLock { _calls } }
    init(home: URL) { self.home = home }

    func run(_ args: [String]) throws -> AgentClientEnvironment.CommandResult {
        lock.withLock { _calls.append(args) }
        let file = home.appendingPathComponent(".claude.json")
        var config = (try? ConfigJSON.parse(String(contentsOf: file, encoding: .utf8))) ?? .object([])
        var servers = config["mcpServers"] ?? .object([])
        switch (args.first, args.dropFirst().first) {
        case ("mcp", "add"):
            // claude mcp add --transport http --scope user NAME URL --header "Authorization: Bearer x"
            let rest = Array(args.dropFirst(2))
            let positional = rest.enumerated().filter { i, a in !a.hasPrefix("--") && !(i > 0 && rest[i - 1].hasPrefix("--")) }.map(\.element)
            let header = rest.firstIndex(of: "--header").map { rest[$0 + 1] } ?? ""
            let value = header.components(separatedBy: ": ").dropFirst().joined(separator: ": ")
            servers.set(positional[0], .object([("type", .string("http")), ("url", .string(positional[1])),
                                                ("headers", .object([("Authorization", .string(value))]))]))
        case ("mcp", "remove"):
            servers.remove(args[2])
        default:
            return .init(status: 1, output: "unknown command")
        }
        config.set("mcpServers", servers)
        try config.pretty().write(to: file, atomically: true, encoding: .utf8)
        return .init(status: 0, output: "")
    }
}

@Suite("Connect AI tools")
struct AgentClientsTests {
    let url = "http://127.0.0.1:48300/mcp"
    let token = "tok-1234567890abcdef1234567890abcdef"

    func connector(_ home: TempHome, tools: [String: String] = [:], claude: FakeClaude? = nil,
                   post: @escaping @Sendable (URL, String?, Data) async throws -> (Int, Data) = { _, _, _ in (500, Data()) }) -> AgentConnector {
        let env = AgentClientEnvironment(
            home: home.url, applicationFolders: [home.url.appendingPathComponent("Applications")],
            findTool: { tools[$0] },
            run: { tool, args in
                guard let claude, tool == tools["claude"] else { return .init(status: 127, output: "not found") }
                return try claude.run(args)
            },
            post: post)
        return AgentConnector(environment: env, url: url, token: token)
    }

    // MARK: JSON clients

    @Test func cursorKeepsOtherServersAndSettingsInOrder() throws {
        let home = try TempHome()
        let original = """
        {
          "theme": "dark",
          "mcpServers": {
            "other": { "command": "node", "args": ["x.js"], "timeout": 1.50 }
          },
          "zeta": 1e3
        }
        """
        try home.write(".cursor/mcp.json", original)
        let c = connector(home)
        #expect(c.status(.cursor).installed)
        #expect(!c.status(.cursor).connected)

        let status = try c.connect(.cursor)
        #expect(status.connected && status.current && status.entries == ["mirror-howl"])
        let text = try #require(home.read(".cursor/mcp.json"))
        let json = try ConfigJSON.parse(text)
        #expect(json.objectPairs?.map(\.0) == ["theme", "mcpServers", "zeta"])
        #expect(json["mcpServers"]?.objectPairs?.map(\.0) == ["other", "mirror-howl"])
        #expect(text.contains("\"timeout\": 1.50") && text.contains("\"zeta\": 1e3")) // numbers as written
        #expect(json["mcpServers"]?["mirror-howl"]?["headers"]?["Authorization"]?.stringValue == "Bearer \(token)")
        // A backup of the file as it was.
        #expect(home.read(".cursor/mcp.json.mirror-howl-backup") == original)
        // Valid JSON for any reader.
        #expect((try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil)

        let removed = try c.remove(.cursor)
        #expect(!removed.connected)
        let after = try ConfigJSON.parse(try #require(home.read(".cursor/mcp.json")))
        #expect(after["mcpServers"]?.objectPairs?.map(\.0) == ["other"])
        #expect(after.objectPairs?.map(\.0) == ["theme", "mcpServers", "zeta"])
    }

    @Test func anEntryUnderAnotherNameIsUpdatedNotDuplicated() throws {
        let home = try TempHome()
        try home.write(".cursor/mcp.json", """
        {"mcpServers": {"phone": {"url": "http://localhost:48300/mcp", "headers": {"Authorization": "Bearer old"}},
                        "mirror_howl": {"url": "http://127.0.0.1:48300/mcp"}}}
        """)
        let c = connector(home)
        let before = c.status(.cursor)
        #expect(before.connected && !before.current && before.entries == ["phone", "mirror_howl"])
        let after = try c.connect(.cursor)
        #expect(after.entries == ["phone"] && after.current)
    }

    @Test func aFileWithCommentsIsNeverWritten() throws {
        let home = try TempHome()
        let jsonc = "{\n  // my servers\n  \"mcpServers\": {}\n}\n"
        try home.write(".cursor/mcp.json", jsonc)
        let c = connector(home)
        #expect(c.status(.cursor).error != nil)
        #expect(throws: HubError.self) { try c.connect(.cursor) }
        #expect(home.read(".cursor/mcp.json") == jsonc)
        #expect(!home.exists(".cursor/mcp.json.mirror-howl-backup"))
    }

    static let vsCodeProfile = "Library/Application Support/Code/User/mcp.json"
    static let copilotGlobal = ".copilot/mcp-config.json"

    /// VS Code's MCP configuration reference: new configurations go to Copilot Global (`~/.copilot/mcp-config.json`,
    /// `mcpServers`); the profile `mcp.json` is deprecated.
    @Test func vsCodeGoesToCopilotGlobal() throws {
        let home = try TempHome()
        try FileManager.default.createDirectory(at: home.url.appendingPathComponent("Library/Application Support/Code"), withIntermediateDirectories: true)
        let c = connector(home)
        #expect(c.status(.vscode).installed && !c.status(.vscode).connected)
        #expect(c.status(.vscode).configPath.hasSuffix(Self.copilotGlobal))
        try c.connect(.vscode)
        let json = try ConfigJSON.parse(try #require(home.read(Self.copilotGlobal)))
        let e = try #require(json["mcpServers"]?["mirror-howl"])
        #expect(e["type"]?.stringValue == "http")
        #expect(e["url"]?.stringValue == url)
        #expect(e["headers"]?["Authorization"]?.stringValue == "Bearer \(token)")
        #expect(e["tools"]?.arrayValue?.compactMap(\.stringValue) == ["*"])
        #expect(!home.exists(Self.vsCodeProfile)) // nothing new in the deprecated place
        // A new file holds a token: readable by its owner only.
        let perms = try FileManager.default.attributesOfItem(atPath: home.url.appendingPathComponent(Self.copilotGlobal).path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
        #expect(c.status(.vscode).current)
        try c.remove(.vscode)
        #expect(!c.status(.vscode).connected)
    }

    /// A config file Connect made is taken away again by Remove, backups with the token too; a file the person had
    /// before stays, even when our entry was its only content.
    @Test func removeLeavesTheFolderAsBeforeConnect() throws {
        let home = try TempHome()
        let c = connector(home)
        try c.connect(.vscode)
        try c.connect(.vscode) // Update: a backup of our own file, with the token
        #expect(home.exists(Self.copilotGlobal + ".mirror-howl-backup"))
        try c.remove(.vscode)
        #expect(!home.exists(Self.copilotGlobal))
        #expect(!home.exists(Self.copilotGlobal + ".mirror-howl-backup"))
        #expect(!c.status(.vscode).connected)

        // The person's own file with only an empty server list: Connect backs it up, Remove writes it back empty.
        try home.write(Self.copilotGlobal, #"{"mcpServers": {}}"#)
        try c.connect(.vscode)
        try c.remove(.vscode)
        let kept = try ConfigJSON.parse(try #require(home.read(Self.copilotGlobal)))
        #expect(kept["mcpServers"]?.objectPairs?.isEmpty == true)
    }

    @Test func copilotHomeIsHonoured() throws {
        let home = try TempHome()
        let env = AgentClientEnvironment(home: home.url, variables: ["COPILOT_HOME": home.url.appendingPathComponent("cop").path], findTool: { _ in nil })
        let c = AgentConnector(environment: env, url: url, token: token)
        try c.connect(.vscode)
        #expect(home.exists("cop/mcp-config.json"))
    }

    /// An entry in the deprecated profile mcp.json is found (connected, not current), moved by Connect (the rest of
    /// that file stays), and Remove cleans both places.
    @Test func vsCodeMovesTheOldProfileEntry() throws {
        let home = try TempHome()
        try home.write(Self.vsCodeProfile, #"{"servers": {"other": {"type": "stdio", "command": "x"}, "mirror-howl": {"type": "http", "url": "http://127.0.0.1:48300/mcp", "headers": {"Authorization": "Bearer old"}}}, "inputs": []}"#)
        let c = connector(home)
        let before = c.status(.vscode)
        #expect(before.connected && !before.current && before.entries == ["mirror-howl"])
        #expect(c.savedConnection(.vscode)?.authorization == "Bearer old")
        let after = try c.connect(.vscode)
        #expect(after.connected && after.current && after.entries == ["mirror-howl"])
        let old = try ConfigJSON.parse(try #require(home.read(Self.vsCodeProfile)))
        #expect(old["servers"]?["mirror-howl"] == nil)
        #expect(old["servers"]?["other"]?["command"]?.stringValue == "x")
        #expect(old["inputs"] != nil)
        #expect(c.savedConnection(.vscode)?.authorization == "Bearer \(token)")
        // Back in the old place by hand, then Remove: gone from both.
        try home.write(Self.vsCodeProfile, #"{"servers": {"mirrorhowl": {"type": "http", "url": "http://localhost:48300/mcp"}}}"#)
        try c.remove(.vscode)
        #expect(!c.status(.vscode).connected)
        #expect(try ConfigJSON.parse(try #require(home.read(Self.vsCodeProfile)))["servers"]?["mirrorhowl"] == nil)
    }

    /// The old profile file with comments (allowed there) is left alone; Connect still writes the new place.
    @Test func vsCodeOldFileWithCommentsIsLeftAlone() throws {
        let home = try TempHome()
        let jsonc = "{\n  // my servers\n  \"servers\": {}\n}\n"
        try home.write(Self.vsCodeProfile, jsonc)
        let c = connector(home)
        #expect(c.status(.vscode).error == nil)
        try c.connect(.vscode)
        #expect(c.status(.vscode).current)
        #expect(home.read(Self.vsCodeProfile) == jsonc)
        try c.remove(.vscode)
        #expect(home.read(Self.vsCodeProfile) == jsonc)
    }

    @Test func claudeDesktopGetsTheStdioBridge() throws {
        let home = try TempHome()
        try home.write("Library/Application Support/Claude/claude_desktop_config.json", #"{"globalShortcut": "Alt+Space"}"#)
        let c = connector(home, tools: ["npx": "/opt/homebrew/bin/npx"])
        #expect(!c.status(.claudeDesktop).needsNode)
        try c.connect(.claudeDesktop)
        let json = try ConfigJSON.parse(try #require(home.read("Library/Application Support/Claude/claude_desktop_config.json")))
        let e = try #require(json["mcpServers"]?["mirror-howl"])
        #expect(e["command"]?.stringValue == "/opt/homebrew/bin/npx")
        #expect(e["args"]?.arrayValue?.compactMap(\.stringValue) == ["-y", "mcp-remote", url, "--header", "Authorization:${MIRROR_HOWL_AUTH}"])
        #expect(e["env"]?["MIRROR_HOWL_AUTH"]?.stringValue == "Bearer \(token)")
        #expect(json["globalShortcut"]?.stringValue == "Alt+Space")
        let saved = try #require(c.savedConnection(.claudeDesktop))
        #expect(saved.url == url && saved.authorization == "Bearer \(token)")
        #expect(connector(home).status(.claudeDesktop).needsNode)
    }

    // MARK: Codex

    @Test func codexTomlKeepsEverythingElse() throws {
        let home = try TempHome()
        let original = """
        model = "gpt-5"

        [mcp_servers.other]
        command = "npx"
        args = ["-y", "thing"]

        [mcp_servers.other.env]
        KEY = "x"

        [profiles.fast]
        model = "mini"
        """
        try home.write(".codex/config.toml", original)
        let c = connector(home)
        #expect(c.status(.codex).installed && !c.status(.codex).connected)
        try c.connect(.codex)
        let text = try #require(home.read(".codex/config.toml"))
        #expect(text.hasPrefix(original))
        #expect(text.hasSuffix("[mcp_servers.mirror-howl]\nurl = \"\(url)\"\nhttp_headers = { Authorization = \"Bearer \(token)\" }\n"))
        #expect(c.status(.codex).current)
        let saved = try #require(c.savedConnection(.codex))
        #expect(saved.url == url && saved.authorization == "Bearer \(token)")

        // A new token replaces the block (one entry, not two).
        var rotated = c
        rotated.token = "tok-new-new-new-new-new-new-new-new-00"
        #expect(!rotated.status(.codex).current)
        try rotated.connect(.codex)
        #expect(rotated.status(.codex).current && rotated.status(.codex).entries == ["mirror-howl"])
        #expect(home.read(".codex/config.toml")?.components(separatedBy: "[mcp_servers.mirror-howl]").count == 2)

        try c.remove(.codex)
        #expect(home.read(".codex/config.toml") == original + "\n")
    }

    @Test func codexWithNoConfigGetsANewFile() throws {
        let home = try TempHome()
        let c = connector(home, tools: ["codex": "/usr/local/bin/codex"])
        #expect(c.status(.codex).installed)
        try c.connect(.codex)
        #expect(home.read(".codex/config.toml") == "[mcp_servers.mirror-howl]\nurl = \"\(url)\"\nhttp_headers = { Authorization = \"Bearer \(token)\" }\n")
        #expect(!home.exists(".codex/config.toml.mirror-howl-backup"))
    }

    // MARK: Claude Code

    @Test func claudeCodeGoesThroughItsCLIAtUserScope() throws {
        let home = try TempHome()
        try home.write(".claude.json", #"{"numStartups": 3, "mcpServers": {"other": {"type": "stdio", "command": "x"}}}"#)
        let fake = FakeClaude(home: home.url)
        let c = connector(home, tools: ["claude": "/usr/local/bin/claude"], claude: fake)
        #expect(c.status(.claudeCode).installed && !c.status(.claudeCode).connected)
        try c.connect(.claudeCode)
        #expect(fake.calls.last == ["mcp", "add", "--transport", "http", "--scope", "user", "mirror-howl", url, "--header", "Authorization: Bearer \(token)"])
        let s = c.status(.claudeCode)
        #expect(s.connected && s.current)
        try c.remove(.claudeCode)
        #expect(fake.calls.last == ["mcp", "remove", "mirror-howl", "--scope", "user"])
        #expect(!c.status(.claudeCode).connected)
        #expect(home.read(".claude.json")?.contains("\"other\"") == true)
    }

    @Test func claudeCodeNotInstalled() throws {
        let home = try TempHome()
        let c = connector(home)
        let s = c.status(.claudeCode)
        #expect(!s.installed && !s.canConnect)
        #expect(throws: HubError.self) { try c.connect(.claudeCode) }
    }

    // MARK: Test button and manual setup

    @Test func testDoesTheHandshakeWithTheSavedToken() async throws {
        let home = try TempHome()
        let seen = FakeCounter()
        let token = self.token
        let c = connector(home, post: { _, auth, body in
            seen.enter(); seen.leave()
            guard auth == "Bearer \(token)" else { return (401, Data()) }
            let method = (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["method"] as? String
            if method == "initialize" { return (200, Data(#"{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18"}}"#.utf8)) }
            return (200, Data(#"{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"a"},{"name":"b"}]}}"#.utf8))
        })
        #expect(await c.test(.cursor).ok == false) // not connected yet
        try c.connect(.cursor)
        let ok = await c.test(.cursor)
        #expect(ok.ok && ok.message.contains("2 Mirror Howl tools"))

        var old = c
        old.token = "tok-old-old-old-old-old-old-old-old-old"
        try old.connect(.cursor) // the file now holds a token the server no longer takes
        let stale = await c.test(.cursor)
        #expect(!stale.ok && stale.message.contains("token is old"))
    }

    /// Against the real MCP server on loopback, with the real HTTP client, for every JSON and TOML tool.
    @Test func testReachesTheRealServer() async throws {
        let server = makeServer(hub: EmptyHub(), token: token)
        let http = HTTPServer(host: "127.0.0.1", port: 0) { await server.handle($0) }
        try http.start()
        defer { http.stop() }
        let home = try TempHome()
        let env = AgentClientEnvironment(home: home.url, findTool: { $0 == "npx" ? "/usr/bin/true" : nil })
        let c = AgentConnector(environment: env, url: "http://127.0.0.1:\(http.port)/mcp", token: token)
        for client in [AgentClient.cursor, .vscode, .claudeDesktop, .codex] {
            try c.connect(client)
            let result = await c.test(client)
            #expect(result.ok, "\(client.name): \(result.message)")
            #expect(result.message.contains("31 Mirror Howl tools"))
        }
        var stale = c
        stale.token = "another-token"
        let refused = await stale.test(.vscode) // reads the saved (right) token: still works
        #expect(refused.ok)
        try stale.connect(.vscode) // now the file holds a token the server does not take
        #expect(await c.test(.vscode).message.contains("token is old"))
    }

    @Test func manualSetupTexts() {
        let c = AgentConnector(environment: AgentClientEnvironment(home: URL(fileURLWithPath: "/nonexistent")), url: url, token: "T")
        #expect(c.manualSetup(.claudeCode) == "claude mcp add --transport http --scope user mirror-howl \(url) --header \"Authorization: Bearer T\"")
        #expect(c.manualSetup(.codex) == "[mcp_servers.mirror-howl]\nurl = \"\(url)\"\nhttp_headers = { Authorization = \"Bearer T\" }")
        for client in [AgentClient.cursor, .vscode, .claudeDesktop] {
            let text = c.manualSetup(client)
            #expect((try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil)
            #expect(text.contains("Bearer T"))
        }
    }

    // MARK: ConfigJSON

    @Test func configJSONRoundTrips() throws {
        let text = #"{"a":[1,-2.5e-3,true,false,null],"b":{"c":"é \"q\" \\ \n é 😀"},"d":{}}"#
        let v = try ConfigJSON.parse(text)
        let again = try ConfigJSON.parse(v.pretty())
        #expect(v == again)
        #expect(v["b"]?["c"]?.stringValue == "é \"q\" \\ \n é 😀")
        #expect(throws: ConfigJSON.ParseError.self) { try ConfigJSON.parse("{\"a\": 1,}") }
        #expect(throws: ConfigJSON.ParseError.self) { try ConfigJSON.parse("{} x") }
    }
}
#endif
