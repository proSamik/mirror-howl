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
            RecordingSettings.View().tabItem { Label("Recording", systemImage: "record.circle") }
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
            LiveSoundSettingsSection()
            Section {
                Toggle("Start sharing when a device first connects", isOn: $model.autoStartSharing)
            } footer: {
                Text("Once each time this app opens, the first time a paired device's app connects, the Mac starts screen sharing with fast touch: it opens the sharing sheet and taps Start Sharing. After that, sharing starts only when you ask. If you stop sharing, on the device or the Mac, it stays stopped until you start it again.")
            }
            Section {
                Toggle("Require Touch ID to open", isOn: Bindable(model.appLock).requireUnlock)
                // A stored value that is not one of the choices would leave the picker blank: show it as 15.
                Picker("Lock after", selection: Binding(
                    get: { [0, 5, 15, 30, 60].contains(model.appLock.idleMinutes) ? model.appLock.idleMinutes : 15 },
                    set: { model.appLock.idleMinutes = $0 })) {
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
                    Text("Connect AI Tools")
                    Spacer()
                    Button { clients.refresh(url: mcp.endpoint, token: mcp.token) } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Refresh")
                    .accessibilityLabel("Refresh")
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
    @State private var selection: Set<ReceivedEntry> = []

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
                Text("Files and photos sent from your iPhone or iPad go here. Screenshots you save go to the Mac's screenshot folder and are listed below too. To send files to a device, drop them on its mirrored screen.")
            }
            Section {
                if model.received.isEmpty && model.receivedItems.isEmpty && model.recordings.isEmpty && model.screenshots.isEmpty {
                    Text("Nothing yet").foregroundStyle(.secondary)
                } else {
                    // The same list as Received Files: right-click a row, Delete takes the selection off the list,
                    // double-click shows a file in Finder.
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        List(selection: $selection) {
                            ForEach(model.received) {
                                ReceivedFileRow(file: $0, now: context.date, showsDevice: true, selectable: true).tag(ReceivedEntry.file($0.path))
                            }
                            ReceivedItemsSection(showsDevice: true, now: context.date)
                            if !model.recordings.isEmpty {
                                Section("Recordings") {
                                    ForEach(model.recordings) {
                                        ReceivedFileRow(file: $0, now: context.date, showsDevice: true, selectable: true).tag(ReceivedEntry.recording($0.path))
                                    }
                                }
                            }
                            if !model.screenshots.isEmpty {
                                Section("Screenshots") {
                                    ForEach(model.screenshots) {
                                        ReceivedFileRow(file: $0, now: context.date, showsDevice: true, selectable: true).tag(ReceivedEntry.screenshot($0.path))
                                    }
                                }
                            }
                        }
                        .listStyle(.inset)
                        .frame(minHeight: 220, idealHeight: 300)
                        .receivedListEditing(selection: $selection)
                    }
                }
            } header: {
                HStack {
                    Text("Recent")
                    Spacer()
                    ClearReceivedButton(files: model.received, items: model.receivedItems, recordings: model.recordings, screenshots: model.screenshots)
                }
            } footer: {
                Text("Click a file to show it in Finder, double-click to open it. Right-click a row to remove it from the list or move it to the Trash; Delete removes the selected rows from the list.")
            }
        }
        .formStyle(.grouped)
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

/// Whether each device's control works: fast touch and its CoreDevice services on iPhone and iPad, the
/// accessibility service on Android. One status per device; the technical details sit behind the info button.
struct ControlSettings: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        Form {
            Section {
                if model.connectedDevices.isEmpty { Text("No device connected").foregroundStyle(.secondary) }
                ForEach(model.connectedDevices) { d in ControlDeviceRow(device: d) }
            } header: { Text("Devices") } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("iPhone and iPad: fast touch through iOS developer services, about 30 ms. Needs Developer Mode and pairing once with a cable.")
                    Text("Android: control through Mirror Howl's accessibility service.")
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// One device in Settings, Control: icon, name, model and method on the left, a status pill on the right.
struct ControlDeviceRow: View {
    let device: DeviceController
    @State private var showInfo = false
    @State private var showAndroidHelp = false
    @State private var copied = false

    private var isApple: Bool { device.family.isApple }
    private var ready: Bool { device.fastTouchReady }
    private var method: String { isApple ? "Fast touch, about 30 ms" : "Accessibility service" }
    private var statusText: String { ready ? "Ready" : (isApple ? "Not ready" : "Off") }
    /// The family (iPhone, iPad) or the Android model under the name, left out when it only repeats the name.
    /// Apple's model identifiers (iPad16,3) are left to the details.
    private var modelText: String? {
        let m = device.info?.model ?? ""
        let text = isApple || m.isEmpty ? device.family.name : m
        return text.caseInsensitiveCompare(device.name) == .orderedSame ? nil : text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: device.family.symbol)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(device.name).fontWeight(.semibold)
                    if let modelText { Text(modelText).font(.caption).foregroundStyle(.secondary) }
                    Text(method).font(.caption).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 8)
                if isApple, !ready {
                    Button { device.startFastTouch(force: true) } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Retry Fast Touch")
                        .accessibilityLabel("Retry Fast Touch")
                }
                statusPill
                Button { showInfo.toggle() } label: { Image(systemName: "info.circle") }
                    .buttonStyle(.borderless)
                    .help("Details")
                    .accessibilityLabel("Details for \(device.name)")
                    .popover(isPresented: $showInfo, arrowEdge: .bottom) { details }
            }
            if !ready { fixLine.padding(.leading, 34) }
        }
        .padding(.vertical, 2)
    }

    private var statusPill: some View {
        let color: Color = ready ? .green : .orange
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(statusText).font(.caption).fontWeight(.medium)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.15), in: Capsule())
        .foregroundStyle(color)
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Status: \(statusText)")
    }

    @ViewBuilder private var fixLine: some View {
        if isApple {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(FastTouchSetupStore.shared.setup(for: device).bannerText)
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                FastTouchSetupButton(device: device)
            }
            .task { await FastTouchSetupStore.shared.refresh(device) }
        } else {
            HStack(spacing: 6) {
                Text("Turn on Mirror Howl in Accessibility.").font(.caption).foregroundStyle(.orange)
                Button("Help") { showAndroidHelp.toggle() }
                    .controlSize(.small)
                    .lineLimit(1)
                    .popover(isPresented: $showAndroidHelp, arrowEdge: .bottom) {
                        Text(DeviceController.androidControlOff)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: 300, alignment: .leading)
                            .padding(14)
                    }
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(device.name).font(.headline)
            Text(device.fastTouchStatus).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let model = device.info?.model, !model.isEmpty {
                Text("Model \(model)").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
            if let udid = device.hardwareUDID {
                HStack(spacing: 8) {
                    Text("UDID \(udid)").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    Button(copied ? "Copied" : "Copy") {
                        copyToPasteboard(udid)
                        copied = true
                        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                    }
                    .controlSize(.small)
                    .lineLimit(1)
                }
            }
            if isApple {
                Button("Retry Fast Touch") { device.startFastTouch(force: true) }.lineLimit(1)
            }
        }
        .frame(width: 320, alignment: .leading)
        .padding(14)
    }
}
