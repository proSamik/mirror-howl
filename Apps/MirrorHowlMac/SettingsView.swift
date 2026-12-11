import AppKit
import SwiftUI
import MirrorHowlKit

/// Settings (⌘,): everything that is not the iPad screen.
struct SettingsView: View {
    var body: some View {
        TabView {
            IPadsSettings().tabItem { Label("Devices", systemImage: "ipad.and.iphone") }
            ControlSettings().tabItem { Label("Control", systemImage: "hand.tap") }
            AgentSettings().tabItem { Label("Agent", systemImage: "sparkles") }
            MacCameraSettings().tabItem { Label("Mac Camera", systemImage: "web.camera") }
            FilesSettings().tabItem { Label("Files", systemImage: "folder") }
        }
        .frame(width: 560, height: 520)
    }
}

struct IPadsSettings: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Paired Devices") {
                if model.pairedDevices.isEmpty { Text("None yet").foregroundStyle(.secondary) }
                ForEach(model.pairedDevices) { paired in
                    HStack {
                        Image(systemName: model.device(paired.deviceId)?.family.symbol ?? "ipad.and.iphone").foregroundStyle(.secondary)
                        VStack(alignment: .leading) {
                            Text(model.displayName(paired.deviceId))
                            Text(model.device(paired.deviceId).map { $0.isConnected ? "Connected: \($0.connectionLabel)" : "Not connected" } ?? "Not connected")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Forget", role: .destructive) { model.forget(paired.deviceId) }
                    }
                }
                OpenPairingButton()
            }
            Section {
                Picker("Appearance", selection: $model.appearance) {
                    ForEach(AppAppearance.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } footer: {
                Text("System follows the Mac. The device frame and its toolbar stay black.")
            }
            Section {
                Picker("Connection", selection: $model.connectionMode) {
                    ForEach(ConnectionMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } footer: {
                Text("Direct connects the device to this Mac over peer-to-peer Wi-Fi, like AirDrop. It is faster and smoother, especially on iPhone. Router goes through your Wi-Fi network instead.")
            }
            Section {
                Toggle("Start sharing when a device first connects", isOn: $model.autoStartSharing)
            } footer: {
                Text("Once each time this app opens, the first time a paired device's app connects, the Mac starts screen sharing with fast touch: it opens the sharing sheet and taps Start Sharing. After that, sharing starts only when you ask. If you stop sharing, on the device or the Mac, it stays stopped until you start it again.")
            }
            Section {
                Toggle("Require Touch ID to open", isOn: Bindable(model.appLock).requireUnlock)
                Picker("Lock after", selection: Bindable(model.appLock).idleMinutes) {
                    ForEach([5, 15, 30, 60], id: \.self) { Text("\($0) minutes idle").tag($0) }
                    Text("Never (only at launch)").tag(0)
                }
                .disabled(!model.appLock.requireUnlock)
            } header: {
                Text("Security")
            } footer: {
                Text("Off by default. When on, the mirror window locks when the app opens and after idle time until you use Touch ID or the Mac login, so nobody at this Mac can control your device. Agents keep working through the token-protected MCP server.")
            }
            Section {
                Text(model.listenerStatus).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct AgentSettings: View {
    @Environment(MacModel.self) private var model
    @State private var showToken = false

    var body: some View {
        let mcp = model.mcp
        let clients = mcp.clients
        Form {
            Section("MCP server") {
                Label(mcp.isRunning ? "Running on \(mcp.endpoint)" : "Stopped",
                      systemImage: mcp.isRunning ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(mcp.isRunning ? .green : .orange)
                if let error = mcp.errorMessage { Text(error).foregroundStyle(.red).font(.caption) }
                if let client = mcp.lastClient {
                    Text("\(client) connected" + (mcp.lastTool.map { ", last tool: \($0)" } ?? "")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                ForEach(AgentClient.allCases) { client in
                    AgentClientRow(
                        client: client, status: clients.statuses[client], note: clients.notes[client],
                        busy: clients.busy == client, disabled: clients.busy != nil || !mcp.isRunning,
                        connect: { clients.connect(client, url: mcp.endpoint, token: mcp.token) },
                        remove: { clients.remove(client, url: mcp.endpoint, token: mcp.token) },
                        test: { clients.test(client, url: mcp.endpoint, token: mcp.token) })
                }
            } header: {
                HStack {
                    Text("Connect AI tools")
                    Spacer()
                    Button("Refresh") { clients.refresh(url: mcp.endpoint, token: mcp.token) }
                        .buttonStyle(.borderless)
                        .disabled(clients.isRefreshing)
                }
            } footer: {
                Text("Connect writes this server and its token into the tool's own settings, keeps everything else there, and saves a backup next to the file (.mirror-howl-backup). New Token updates every connected tool.")
            }
            Section("Set up by hand") {
                ManualAgentSetup(url: mcp.endpoint, token: mcp.token, stdioCommand: mcp.stdioCommand, showToken: $showToken,
                                 newToken: { mcp.regenerateToken() })
            }
        }
        .formStyle(.grouped)
        .onAppear { clients.refresh(url: mcp.endpoint, token: mcp.token) }
    }
}

struct FilesSettings: View {
    @Environment(MacModel.self) private var model
    /// The file waiting for "Move to Trash" to be confirmed.
    @State private var trashing: ReceivedFileInfo?

    var body: some View {
        Form {
            Section {
                if let folder = try? MacFolders.received() {
                    LabeledContent("Folder", value: folder.path)
                    Button("Open in Finder") { NSWorkspace.shared.open(folder) }
                }
            } header: {
                Text("Received from devices")
            } footer: {
                Text("Files and photos sent from your iPhone or iPad, and screenshots you save, go here. To send files to a device, drop them on its mirrored screen.")
            }
            Section {
                if model.received.isEmpty { Text("Nothing yet").foregroundStyle(.secondary) }
                ForEach(model.received.prefix(12)) { file in
                    HStack {
                        Text(file.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)]) }
                            .buttonStyle(.borderless)
                        Menu {
                            recentActions(file)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("More")
                    }
                    .contextMenu { recentActions(file) }
                }
            } header: {
                HStack {
                    Text("Recent")
                    Spacer()
                    Button("Clear") { model.removeFromRecent(model.received) }
                        .buttonStyle(.borderless)
                        .disabled(model.received.isEmpty)
                        .help("Clears the list. The files stay in the folder.")
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Move \(trashing?.name ?? "this file") to the Trash?", isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } }),
                            titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) { if let file = trashing { model.trash(file) }; trashing = nil }
        }
    }

    @ViewBuilder private func recentActions(_ file: ReceivedFileInfo) -> some View {
        Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: file.path)) }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)]) }
        Divider()
        Button("Remove from List") { model.removeFromRecent([file]) }
        Button("Move to Trash…", role: .destructive) { trashing = file }
    }
}

struct MacCameraSettings: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        let cam = model.macCamera
        Form {
            Section {
                Toggle("Use iPhone or iPad as Mac camera", isOn: Bindable(cam).enabled)
                LabeledContent("Camera extension", value: cam.status.text)
                if cam.status == .active {
                    LabeledContent("In use by an app", value: cam.inUse ? "Yes" : "No")
                    WebcamSourcePicker()
                    if let name = cam.feedingDeviceName { LabeledContent("Sending now", value: name) }
                }
                HStack {
                    Button("Install Camera Extension") { cam.install() }
                        .disabled(cam.status == .active || !CameraExtensionInstaller.isInApplicationsFolder)
                    Button("Uninstall") { cam.uninstall() }
                        .disabled(cam.status == .notInstalled || cam.status == .needsApplicationsFolder)
                }
            } header: {
                Text("Mirror Howl Camera")
            } footer: {
                Text("Shows your iPhone or iPad camera as a webcam named Mirror Howl Camera in FaceTime, Zoom, OBS, browsers and other apps. When an app starts using it, the device camera turns on (front camera); it turns off 10 seconds after the last app stops. The app must be in the Applications folder to install the extension. After installing, approve it in System Settings, General, Login Items & Extensions, Camera Extensions.")
            }
        }
        .formStyle(.grouped)
    }
}

/// Whether each device's control works: fast touch and its CoreDevice services.
struct ControlSettings: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        Form {
            Section {
                if model.connectedDevices.isEmpty { Text("No device connected").foregroundStyle(.secondary) }
                ForEach(model.connectedDevices) { d in
                    if !d.family.isApple {
                        // No CoreDevice on Android: its accessibility service is the control, no fast touch or retry.
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: d.family.symbol)
                                Text(d.name).bold()
                                Spacer()
                                Text(d.fastTouchReady ? "Accessibility" : "Off on the phone")
                                    .foregroundStyle(d.fastTouchReady ? .green : .orange)
                            }
                            Text(d.fastTouchStatus).font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: d.family.symbol)
                            Text(d.name).bold()
                            Spacer()
                            Text(d.fastTouchReady ? "Fast touch (CoreDevice)" : "Not set up")
                                .foregroundStyle(d.fastTouchReady ? .green : .orange)
                        }
                        Text(d.fastTouchStatus).font(.caption).foregroundStyle(.secondary)
                        if let udid = d.hardwareUDID { Text("UDID \(udid)").font(.caption2).foregroundStyle(.tertiary).textSelection(.enabled) }
                        Button("Retry Fast Touch") { d.startFastTouch(force: true) }
                            .controlSize(.small)
                    }
                    }
                }
            } header: { Text("Devices") } footer: {
                Text("Fast touch sends taps, swipes, buttons and typing in about 30 ms, through the developer services in iOS and iPadOS 27. The same services open apps, read the clipboard, rotate the screen and start sharing. It needs Developer Mode on the device, and the device paired with this Mac (connect it once with a cable and trust this Mac).")
            }
        }
        .formStyle(.grouped)
    }
}
