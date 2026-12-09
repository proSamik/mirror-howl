import AppKit
import SwiftUI
import MirrorKit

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
        .frame(width: 520, height: 440)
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
                            Text(paired.name)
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
                Picker("Connection", selection: $model.connectionMode) {
                    ForEach(ConnectionMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } footer: {
                Text("Direct connects the device to this Mac over peer-to-peer Wi-Fi, like AirDrop. It is faster and smoother, especially on iPhone. Router goes through your Wi-Fi network instead.")
            }
            Section {
                Toggle("Start sharing automatically", isOn: $model.autoStartSharing)
            } footer: {
                Text("When a paired device connects or is unlocked, the Mac starts screen sharing through the Agent Bridge. It does not restart sharing you stopped from the Mac.")
            }
            Section {
                Toggle("Require Touch ID or the Mac login", isOn: Bindable(model.appLock).requireUnlock)
                Picker("Lock after", selection: Bindable(model.appLock).idleMinutes) {
                    ForEach([5, 15, 30, 60], id: \.self) { Text("\($0) minutes idle").tag($0) }
                    Text("Never (only at launch)").tag(0)
                }
                .disabled(!model.appLock.requireUnlock)
            } header: {
                Text("Security")
            } footer: {
                Text("Locks the mirror window when the app opens and after idle time, so nobody at this Mac can control your device. Agents keep working through the token-protected MCP server.")
            }
            Section("Agent Bridge") {
                if model.connectedDevices.isEmpty {
                    Text("Connect a device to set its Agent Bridge address.").foregroundStyle(.secondary)
                }
                ForEach(model.connectedDevices) { device in
                    BridgeAddressRow(device: device)
                }
            }
            Section {
                Text(model.listenerStatus).font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

struct BridgeAddressRow: View {
    let device: DeviceController
    @State private var host = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle().fill(device.bridgeReady ? .green : .orange).frame(width: 8, height: 8)
                Text(device.name)
                Spacer()
                TextField("Address (auto)", text: $host)
                    .frame(width: 180)
                    .onSubmit { device.bridgeHostOverride = host }
            }
            Text(device.bridgeMessage).font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { host = device.bridgeHostOverride }
    }
}

struct AgentSettings: View {
    @Environment(MacModel.self) private var model
    @State private var showToken = false

    var body: some View {
        let mcp = model.mcp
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
            Section("Add to Claude Code") {
                Text(showToken ? mcp.claudeCommand : mcp.claudeCommand.replacingOccurrences(of: mcp.token, with: "<token>"))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                HStack {
                    Button("Copy Command") { copyToPasteboard(mcp.claudeCommand) }
                    Button(showToken ? "Hide Token" : "Show Token") { showToken.toggle() }
                    Button("New Token") { mcp.regenerateToken() }
                }
            }
            Section {
                Button("Copy stdio Command") { copyToPasteboard(mcp.stdioCommand) }
            } header: {
                Text("Clients that only speak stdio")
            } footer: {
                Text("Uses mcp/device-mirroring-mcp.mjs from the repository (Node 18 or later). The server only listens on this Mac.")
            }
        }
        .formStyle(.grouped)
    }
}

struct FilesSettings: View {
    @Environment(MacModel.self) private var model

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
            Section("Recent") {
                if model.received.isEmpty { Text("Nothing yet").foregroundStyle(.secondary) }
                ForEach(model.received.prefix(12)) { file in
                    HStack {
                        Text(file.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)]) }
                            .buttonStyle(.borderless)
                    }
                }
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
                    if let name = cam.feedingDeviceName { LabeledContent("Picture from", value: name) }
                }
                HStack {
                    Button("Install Camera Extension") { cam.install() }
                        .disabled(cam.status == .active || !CameraExtensionInstaller.isInApplicationsFolder)
                    Button("Uninstall") { cam.uninstall() }
                        .disabled(cam.status == .notInstalled || cam.status == .needsApplicationsFolder)
                }
            } header: {
                Text("Device Mirroring Camera")
            } footer: {
                Text("Shows your iPhone or iPad camera as a webcam named Device Mirroring Camera in FaceTime, Zoom, OBS, browsers and other apps. When an app starts using it, the device camera turns on (front camera); it turns off 10 seconds after the last app stops. The app must be in the Applications folder to install the extension. After installing, approve it in System Settings, General, Login Items & Extensions, Camera Extensions.")
            }
        }
        .formStyle(.grouped)
    }
}

/// How touches reach each device: fast touch (CoreDevice HID, about 30 ms) or the Agent Bridge (about 1.3 s).
struct ControlSettings: View {
    @Environment(MacModel.self) private var model
    @State private var installing = false
    @State private var installOutput: String?
    @State private var installed = HIDHelperInstall.isInstalled

    var body: some View {
        Form {
            Section {
                LabeledContent("Fast touch helper", value: installed ? "Installed" : "Not installed")
                HStack {
                    Button(installed ? "Reinstall Fast Touch" : "Install Fast Touch") { install() }
                        .disabled(installing)
                    if installing { ProgressView().controlSize(.small) }
                }
                if let installOutput { Text(installOutput).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            } header: { Text("Fast touch (CoreDevice)") } footer: {
                Text("Taps, swipes and buttons in about 30 ms, through the developer services in iOS and iPadOS 27. Needs Python 3 (brew install python), Developer Mode on the device, and the device paired with this Mac (connect it once with a cable and trust this Mac). Text input still uses the Agent Bridge.")
            }
            Section("Devices") {
                if model.connectedDevices.isEmpty { Text("No device connected").foregroundStyle(.secondary) }
                ForEach(model.connectedDevices) { d in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: d.family.symbol)
                            Text(d.name).bold()
                            Spacer()
                            Text(d.fastTouchReady ? "Fast touch (CoreDevice)" : d.bridgeReady ? "Agent Bridge" : "Not set up")
                                .foregroundStyle(d.fastTouchReady ? .green : d.bridgeReady ? .primary : .orange)
                        }
                        Text(d.fastTouchStatus).font(.caption).foregroundStyle(.secondary)
                        if let udid = d.hardwareUDID { Text("UDID \(udid)").font(.caption2).foregroundStyle(.tertiary).textSelection(.enabled) }
                        Button("Retry Fast Touch") { d.startFastTouch(force: true) }
                            .controlSize(.small)
                            .disabled(!installed)
                    }
                }
            }
            Section {
                Text("The Agent Bridge (WebDriverAgent) is optional for touches once fast touch works. Agents still use it to read the screen's elements (get_ui_tree, tap_element), type text, rotate and start sharing.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func install() {
        installing = true
        installOutput = "Installing (this takes a minute)"
        Task { @MainActor in
            let r = await HIDHelperInstall.install()
            installing = false
            installed = HIDHelperInstall.isInstalled
            installOutput = r.ok ? "Installed." : r.output
            if r.ok { for d in model.connectedDevices { d.startFastTouch(force: true) } }
        }
    }
}
