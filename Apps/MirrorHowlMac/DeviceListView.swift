import AppKit
import SwiftUI
import MirrorHowlKit

/// The main window with no device in it: every paired device with its state and quick actions, like a control
/// center, then the devices nearby that can be paired. Device windows open only from here (Open), the menu bar or
/// the Device menu; closing one does not disconnect the device.
struct DeviceListView: View {
    @Environment(MacModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(decorative: "AppLogo").resizable().frame(width: 34, height: 34)
                Text("Mirror Howl").font(.title2.weight(.semibold))
                Spacer()
                if !model.pairedDevices.isEmpty && model.availableUnpaired.isEmpty {
                    // The scan for unpaired devices runs quietly; the Available section shows once it finds one.
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .foregroundStyle(.tertiary)
                        .symbolEffect(.variableColor.iterative, options: .repeat(.continuous))
                        .help("Looking for devices nearby")
                        .accessibilityLabel("Looking for devices nearby")
                }
                OpenPairingButton().buttonStyle(.bordered)
                Button { openSettings() } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Settings")
                    .buttonStyle(.bordered)
                    .help("Settings  ⌘,")
            }
            if model.pairedDevices.isEmpty {
                ScrollView { PairingView(isWindow: false).frame(maxWidth: 520).frame(maxWidth: .infinity) }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        DeviceGrid()
                        // Available only while the scan finds unpaired devices, near the top so it is noticed.
                        if !model.availableUnpaired.isEmpty {
                            Divider().padding(.vertical, 8)
                            AvailableDevicesList(showsHint: false)
                        }
                        Divider().padding(.vertical, 8)
                        RecentReceivedFiles()
                    }
                }
                Text("Devices connect by themselves when \(AppName.inline()) is open on them and both are on the same Wi-Fi.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
        .padding(24)
        .onAppear { model.openWindowAction = openWindow }
    }
}

/// The paired devices as cards, two per row, or one per row when the window is narrow. Cards in a row share the
/// row's height; an odd last card keeps one column, on the left.
struct DeviceGrid: View {
    @Environment(MacModel.self) private var model
    static let twoColumnWidth: CGFloat = 640

    var body: some View {
        ViewThatFits(in: .horizontal) {
            rows(columns: 2).frame(minWidth: Self.twoColumnWidth)
            rows(columns: 1)
        }
    }

    private func rows(columns: Int) -> some View {
        let devices = model.pairedDevices
        let rowCount = (devices.count + columns - 1) / columns
        return VStack(spacing: 10) {
            ForEach(0..<rowCount, id: \.self) { row in
                HStack(alignment: .top, spacing: 10) {
                    ForEach(0..<columns, id: \.self) { column in
                        let index = row * columns + column
                        if index < devices.count {
                            DeviceRow(paired: devices[index]).frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// One paired device as a card: symbol, name, family and state with Forget at the top right, then the webcam
/// switch and the sharing buttons on one line: Start Sharing (prominent) while not shared, which opens the window once
/// the first picture arrives; Stop Sharing and Open (prominent) while shared. Open also shows while only the camera
/// streams. A device that is not connected shows its state only. Open stays in the card's right-click menu.
struct DeviceRow: View {
    @Environment(MacModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let paired: PairedDevice
    @State private var confirmForget = false
    @State private var hovering = false
    @State private var renaming = false
    @State private var newName = ""

    var body: some View {
        let device = model.device(paired.deviceId)
        let connected = device?.isConnected == true
        let family = model.family(of: paired.deviceId)
        let name = model.displayName(paired.deviceId)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: family?.symbol ?? "ipad.and.iphone")
                    .font(.system(size: 22, weight: .thin))
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.headline).lineLimit(1)
                    HStack(spacing: 6) {
                        Circle().fill(connected ? Color.green : Color.secondary.opacity(0.5)).frame(width: 7, height: 7)
                        Text("\(family?.name ?? "iPhone or iPad"), \(device.map(Self.status) ?? "Not connected")")
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1)
                        if connected { windowBadge }
                    }
                }
                Spacer(minLength: 8)
                Button { confirmForget = true } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help("Forget This Device")
                    .accessibilityLabel("Forget \(name)")
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                if let device, connected {
                    Toggle("Webcam", isOn: webcamBinding(device))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .help("Use this \(device.family.name) as Mirror Howl Camera in other Mac apps")
                        .fixedSize()
                    Spacer(minLength: 4)
                    if device.hasScreen {
                        ShareButton(device: device)
                        openButton(name: name, prominent: true)
                    } else {
                        ShareButton(device: device, opensWindow: true, prominent: true)
                        if device.cameraOn { openButton(name: name, prominent: false) }
                    }
                } else {
                    Spacer(minLength: 0)
                }
            }
            // The buttons' height even when none shows, so cards stay the same height.
            .frame(minHeight: 22)
            .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(hovering && connected ? AnyShapeStyle(.background.tertiary) : AnyShapeStyle(.background.secondary),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        // The whole card opens the device, like Open (its buttons keep their own clicks).
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { hovering = $0 }
        .pointerStyle(canOpen(device) ? .link : nil)
        .onTapGesture { if canOpen(device) { open() } }
        .help(canOpen(device) ? "Open \(name)" : "")
        .contextMenu {
            Button("Open") { open() }.disabled(!connected)
            Button("Rename…") { newName = name; renaming = true }
            Divider()
            Button("Forget…", role: .destructive) { confirmForget = true }
        }
        .alert("Rename \(name)", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Rename") { model.rename(paired.deviceId, to: newName) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Shown on this Mac and to agents. Leave it empty to use the device's own name.")
        }
        .confirmationDialog("Forget \(name)?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget", role: .destructive) { model.forget(paired.deviceId) }
        } message: {
            Text("It disconnects now. To use it again, pair it again.")
        }
    }

    private func open() { model.showWindow(of: paired.deviceId) { openWindow(value: $0) } }

    /// The window has something to show: the screen or the camera.
    private func canOpen(_ device: DeviceController?) -> Bool {
        guard let device, device.isConnected else { return false }
        return device.hasScreen || device.cameraOn
    }

    @ViewBuilder private func openButton(name: String, prominent: Bool) -> some View {
        let button = Button("Open") { open() }
            .fixedSize()
            .help("Open the window of \(name)")
            .accessibilityLabel("Open \(name)")
        if prominent { button.buttonStyle(.borderedProminent) } else { button.buttonStyle(.bordered) }
    }

    /// "Showing" while its window is open, else "Window closed".
    @ViewBuilder private var windowBadge: some View {
        if model.shownDevices.contains(paired.deviceId) {
            Text("Showing")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Color.accentColor.opacity(0.2), in: Capsule())
                .foregroundStyle(Color.accentColor)
        } else {
            Text("Window closed").font(.caption).foregroundStyle(.tertiary)
        }
    }

    /// "Sharing its screen, camera on" in plain words.
    static func status(_ d: DeviceController) -> String {
        guard d.isConnected else { return "Not connected" }
        var parts = [d.hasScreen ? "Sharing its screen" : "Connected"]
        if d.cameraOn { parts.append("camera on") }
        if d.isLocked { parts.append("locked") }
        return parts.joined(separator: ", ")
    }

    private func webcamBinding(_ device: DeviceController) -> Binding<Bool> {
        let cam = model.macCamera
        return Binding(get: { cam.enabled && cam.sourceDeviceId == device.id }, set: { on in
            if on { cam.sourceDeviceId = device.id; cam.enabled = true } else { cam.enabled = false }
        })
    }
}

/// Start Sharing; "Starting…" with a spinner (disabled) while it starts; Stop Sharing while shared. The width stays the
/// same in every state. Starting from the list opens the device's window once the first picture arrives.
struct ShareButton: View {
    @Environment(MacModel.self) private var model
    let device: DeviceController
    var opensWindow = false
    var prominent = false

    var body: some View {
        let button = Button {
            if device.hasScreen {
                model.run(on: device) { try await device.stopScreenShare() }
            } else if opensWindow {
                model.startSharingAndOpen(device)
            } else {
                model.run(on: device) { try await device.startScreenShare() }
            }
        } label: {
            ZStack {
                Text("Start Sharing").hidden() // the widest state keeps the width
                if device.hasScreen {
                    Text("Stop Sharing")
                } else if device.isStartingShare {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Starting…") }
                } else {
                    Text("Start Sharing")
                }
            }
            .lineLimit(1)
            .padding(.horizontal, prominent ? 6 : 0)
        }
        .fixedSize()
        // Android can start without control (the person taps Start); iPhone and iPad need fast touch.
        .disabled(device.isStartingShare || (!device.hasScreen && device.family.isApple && !device.fastTouchReady))
        .help(device.hasScreen ? "Stop sharing the screen"
              : !device.family.isApple ? "Asks the phone to start sharing"
              : device.fastTouchReady ? "Opens the sharing sheet on the device and taps Start Sharing" : "Needs fast touch (Settings, Control)")
        .accessibilityLabel(device.hasScreen ? "Stop Sharing \(device.name)" : device.isStartingShare ? "Starting to share \(device.name)"
                            : "Start Sharing \(device.name)")
        if prominent { button.buttonStyle(.borderedProminent) } else { button }
    }
}

/// "Available": devices nearby with the app open and not paired (like Bluetooth's list), each with Pair.
struct AvailableDevicesList: View {
    @Environment(MacModel.self) private var model
    /// The hint while nothing is found; the device list shows this list only once something is found.
    var showsHint = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Available").font(.headline)
                ProgressView().controlSize(.mini)
            }
            if showsHint && model.availableUnpaired.isEmpty {
                Text("Open \(AppName.inline()) on an iPhone or iPad nearby to see it here.")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.availableUnpaired) { device in AvailableRow(device: device) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct AvailableRow: View {
    @Environment(MacModel.self) private var model
    let device: AvailableDevice

    var body: some View {
        let invite = model.invites[device.id]
        HStack(spacing: 14) {
            Image(systemName: device.family?.symbol ?? "ipad.and.iphone")
                .font(.system(size: 24, weight: .thin))
                .frame(width: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(model.displayName(unpairedId: device.id, name: device.name, model: device.model)).font(.headline).lineLimit(1)
                Text(detail(invite)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            switch invite {
            case .connecting:
                ProgressView().controlSize(.small)
                Button("Cancel") { model.cancelInvite(device.id) }
            case .waiting(let number):
                Text(ApprovalPairing.spaced(number)).font(.title3.monospacedDigit().weight(.semibold))
                Button("Cancel") { model.cancelInvite(device.id) }
            default:
                Button("Pair") { model.invite(device) }.fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func detail(_ invite: OutgoingInvite?) -> String {
        switch invite {
        case .connecting: "Asking \(device.name)"
        case .waiting: "Make sure \(device.name) shows this number, then tap Allow on it."
        case .failed(let message): message
        case nil: "\(device.family?.name ?? "iPhone or iPad") Device"
        }
    }
}

/// The menu bar icon. It is always on screen, so it also opens the pairing window when a device asks to pair (no
/// other view may be open then).
struct MenuBarLabel: View {
    @Environment(MacModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(systemName: "ipad.and.iphone")
            .accessibilityLabel("Mirror Howl")
            .onAppear { if model.openWindowAction == nil { model.openWindowAction = openWindow } }
            .onChange(of: model.incomingApproval?.id) { _, id in
                guard id != nil else { Self.keepPairingWindowOnTop(false); return }
                NSApp.activate()
                openWindow(id: PairingView.windowID)
                Self.keepPairingWindowOnTop(true)
            }
            .onChange(of: model.windowRequest?.at) { _, _ in
                guard let id = model.windowRequest?.deviceId else { return }
                model.showWindow(of: id) { openWindow(value: $0) }
            }
    }

    /// While a device waits for Allow, the pairing window floats above other apps' windows: macOS may ignore
    /// `NSApp.activate()` when another app is in front, which would leave the request hidden behind it. Back to a
    /// normal window once it is answered. The window is created asynchronously, so look for it a few times.
    @MainActor static func keepPairingWindowOnTop(_ onTop: Bool, attempt: Int = 0) {
        let window = NSApp.windows.first { $0.identifier?.rawValue.hasPrefix(PairingView.windowID) == true }
        guard let window else {
            if onTop, attempt < 10 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { keepPairingWindowOnTop(true, attempt: attempt + 1) }
            }
            return
        }
        window.level = onTop ? .floating : .normal
        guard onTop else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.orderFrontRegardless()
        window.makeKey()
    }
}

/// The menu bar menu: every paired device (Open), all devices, Pair New Device and Settings.
struct MirrorHowlMenu: View {
    @Environment(MacModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        ForEach(model.pairedDevices) { paired in
            let device = model.device(paired.deviceId)
            Button {
                model.showWindow(of: paired.deviceId) { openWindow(value: $0) }
            } label: {
                Label("Open \(model.displayName(paired.deviceId)) (\(device.map(DeviceRow.status) ?? "Not connected"))",
                      systemImage: model.family(of: paired.deviceId)?.symbol ?? "ipad.and.iphone")
            }
            .disabled(device?.isConnected != true)
            if let device, device.isConnected {
                // Menus show no spinner: "Sharing…" while it starts.
                if device.hasScreen {
                    Button("Stop Sharing") { model.run(on: device) { try await device.stopScreenShare() } }
                } else if device.isStartingShare {
                    Button("Sharing…") {}.disabled(true)
                } else if !device.family.isApple || device.fastTouchReady {
                    Button("Start Sharing") { model.startSharingAndOpen(device) }
                }
            }
        }
        if model.pairedDevices.isEmpty { Text("No paired devices") }
        Divider()
        Button("Show All Devices") { model.showList { openWindow(id: MainWindow.listWindowID) } }
        Button("Pair New Device") { NSApp.activate(); openWindow(id: PairingView.windowID) }
        Button("Settings…") { NSApp.activate(); openSettings() }
        Divider()
        Button("Quit Mirror Howl") { NSApp.terminate(nil) }
    }
}
