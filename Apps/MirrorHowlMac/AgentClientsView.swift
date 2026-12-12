import AppKit
import Observation
import SwiftUI
import MirrorHowlKit

/// The AI Tools in Settings, Agent: their state and the Connect, Update, Remove and Test actions. File and CLI work
/// runs off the main thread.
@MainActor
@Observable
final class AgentConnections {
    struct Note: Equatable { var ok: Bool; var text: String }

    private(set) var statuses: [AgentClient: AgentClientStatus] = [:]
    private(set) var busy: AgentClient?
    private(set) var notes: [AgentClient: Note] = [:]
    private(set) var isRefreshing = false

    func connector(url: String, token: String) -> AgentConnector {
        AgentConnector(environment: .live(), url: url, token: token)
    }

    func refresh(url: String, token: String) {
        guard !isRefreshing else { return }
        isRefreshing = true
        let connector = connector(url: url, token: token)
        Task {
            let list = await Task.detached { AgentClient.allCases.map { connector.status($0) } }.value
            for s in list { statuses[s.client] = s }
            isRefreshing = false
        }
    }

    func connect(_ client: AgentClient, url: String, token: String) {
        let wasConnected = statuses[client]?.connected == true
        run(client, url: url, token: token) { connector in
            let status = try connector.connect(client)
            return (status, Note(ok: true, text: (wasConnected ? "Updated. " : "Connected. ") + client.afterConnect))
        }
    }

    func remove(_ client: AgentClient, url: String, token: String) {
        run(client, url: url, token: token) { connector in
            (try connector.remove(client), Note(ok: true, text: "Removed from \(client.name)."))
        }
    }

    func test(_ client: AgentClient, url: String, token: String) {
        guard busy == nil else { return }
        busy = client
        notes[client] = nil
        let connector = connector(url: url, token: token)
        Task {
            let result = await connector.test(client)
            notes[client] = Note(ok: result.ok, text: result.message)
            busy = nil
        }
    }

    /// The token or address changed: every tool that was connected gets the new one, so it keeps working.
    func serverChanged(oldURL: String, oldToken: String, url: String, token: String) {
        let old = connector(url: oldURL, token: oldToken), new = connector(url: url, token: token)
        Task {
            let updated = await Task.detached { () -> [AgentClientStatus] in
                AgentClient.allCases.compactMap { client in
                    guard old.status(client).connected else { return nil }
                    return try? new.connect(client)
                }
            }.value
            for s in updated { statuses[s.client] = s; notes[s.client] = Note(ok: true, text: "Updated with the new token.") }
            refresh(url: url, token: token)
        }
    }

    private func run(_ client: AgentClient, url: String, token: String,
                     _ work: @escaping @Sendable (AgentConnector) throws -> (AgentClientStatus, Note)) {
        guard busy == nil else { return }
        busy = client
        notes[client] = nil
        let connector = connector(url: url, token: token)
        Task {
            let result = await Task.detached { () -> Result<(AgentClientStatus, Note), Error> in Result { try work(connector) } }.value
            switch result {
            case .success(let (status, note)):
                statuses[client] = status
                notes[client] = note
            case .failure(let error):
                notes[client] = Note(ok: false, text: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                statuses[client] = await Task.detached { connector.status(client) }.value
            }
            busy = nil
        }
    }
}

/// One row per AI tool: its state and the buttons.
struct AgentClientRow: View {
    let client: AgentClient
    let status: AgentClientStatus?
    let note: AgentConnections.Note?
    let busy: Bool
    let disabled: Bool
    let connect: () -> Void
    let remove: () -> Void
    let test: () -> Void

    enum State { case connected, update, notConnected, notInstalled, unreadable, checking }

    var state: State {
        guard let status else { return .checking }
        if status.error != nil { return .unreadable }
        if status.connected { return status.current ? .connected : .update }
        return status.installed ? .notConnected : .notInstalled
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                AgentClientIcon(client: client)
                VStack(alignment: .leading, spacing: 2) {
                    Text(client.name).fontWeight(.medium)
                    stateLabel
                }
                Spacer(minLength: 8)
                if busy { ProgressView().controlSize(.small) }
                buttons
            }
            if let note {
                Text(note.text)
                    .font(.caption)
                    .foregroundStyle(note.ok ? Color.secondary : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 34)
            } else if let error = status?.error {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true).padding(.leading, 34)
            } else if client == .claudeDesktop, status?.needsNode == true, state != .notInstalled {
                Text("Claude Desktop starts the connection with Node.js (npx), which was not found. Install Node.js first.")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true).padding(.leading, 34)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var stateLabel: some View {
        switch state {
        case .connected: Label("Connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .update: Label("Connected, needs the new token", systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .notConnected: Label("Not connected", systemImage: "circle").foregroundStyle(.secondary)
        case .notInstalled: Label("Not installed", systemImage: "minus.circle").foregroundStyle(.secondary)
        case .unreadable: Label("Config not readable", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
        case .checking: Label("Checking", systemImage: "ellipsis.circle").foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack(spacing: 6) {
            switch state {
            case .connected:
                Button("Test", action: test)
                Button("Remove", role: .destructive, action: remove)
            case .update:
                Button("Update", action: connect).buttonStyle(.borderedProminent)
                Button("Remove", role: .destructive, action: remove)
            case .notConnected, .notInstalled:
                Button("Connect", action: connect)
                    .buttonStyle(.borderedProminent)
                    .disabled(status?.canConnect == false || (client == .claudeCode && state == .notInstalled))
            case .unreadable, .checking:
                EmptyView()
            }
        }
        .lineLimit(1)
        .fixedSize()
        .disabled(disabled)
    }

}

/// The mark before each tool's name: each owner's official logo, unmodified, only to identify the tool (see NOTICE).
/// About 20 pt each, with room around it.
struct AgentClientIcon: View {
    let client: AgentClient

    var body: some View {
        Group {
            switch client {
            case .codex:
                // The official SVG carries OpenAI's clear space around the Blossom (about half the canvas), so it is
                // drawn larger than the slot; the Blossom itself comes out about 20 pt.
                Image("OpenAIBlossom").resizable().scaledToFit().frame(width: 40, height: 40)
            case .cursor:
                Image("CursorCube").resizable().scaledToFit().frame(width: 20, height: 20)
            case .claudeCode, .claudeDesktop:
                Image("ClaudeSymbol").resizable().scaledToFit().frame(width: 20, height: 20)
            case .vscode:
                Image("VSCodeIcon").resizable().scaledToFit().frame(width: 20, height: 20)
            }
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }
}

/// Copyable setup for doing it by hand, or for any other MCP client. The token is hidden on screen until asked for;
/// Copy always copies it.
struct ManualAgentSetup: View {
    enum Choice: Hashable { case client(AgentClient), stdio }

    let url: String
    let token: String
    let stdioCommand: String
    @Binding var showToken: Bool
    let newToken: () -> Void
    @State private var choice: Choice = .client(.claudeCode)
    @State private var copied = false

    var text: String {
        switch choice {
        case .client(let c): return AgentConnector(environment: AgentClientEnvironment(home: URL(fileURLWithPath: "/")), url: url, token: token).manualSetup(c)
        case .stdio: return stdioCommand
        }
    }

    var placeText: String {
        switch choice {
        case .client(let c): return c == .claudeCode ? "Run in Terminal:" : "Add to \(c.configLabel):"
        case .stdio: return "For clients that only start commands (stdio), with mcp/mirror-howl-mcp.mjs from the repository (Node 18 or later):"
        }
    }

    var body: some View {
        Picker("Tool", selection: $choice) {
            ForEach(AgentClient.allCases) { Text($0.name).tag(Choice.client($0)) }
            Text("Other (stdio)").tag(Choice.stdio)
        }
        VStack(alignment: .leading, spacing: 6) {
            Text(placeText).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(showToken ? text : text.replacingOccurrences(of: token, with: "<token>"))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        }
        HStack {
            Button(copied ? "Copied" : "Copy") {
                copyToPasteboard(text)
                copied = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
            }
            Button(showToken ? "Hide Token" : "Show Token") { showToken.toggle() }
            Spacer()
            Button("New Token", action: newToken)
        }
        .lineLimit(1)
    }
}
