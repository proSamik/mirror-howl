import PhotosUI
import ReplayKit
import SwiftUI
import UniformTypeIdentifiers
import MirrorKit

@main
struct MirrorPadApp: App {
    @State private var model = PadModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
                .task { model.start() }
                .onChange(of: scenePhase) { _, phase in
                    model.scenePhaseChanged(active: phase == .active)
                    if phase == .active, model.isPaired, !model.isConnected { model.connect() }
                }
        }
    }
}

struct ContentView: View {
    @Environment(PadModel.self) private var model
    @State private var code = ""
    @State private var importingFiles = false
    @State private var pickedPhotos: [PhotosPickerItem] = []

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                if let banner = model.banner {
                    Section {
                        HStack(alignment: .top) {
                            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                            VStack(alignment: .leading, spacing: 8) {
                                Text(banner.text)
                                if banner.action == .openSettings {
                                    Button("Open Settings") {
                                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                                    }
                                    .font(.callout.bold())
                                }
                            }
                            Spacer()
                            Button { model.banner = nil } label: { Image(systemName: "xmark").foregroundStyle(.secondary) }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Dismiss")
                        }
                    }
                }
                macSection
                if model.isPaired {
                    screenSection
                    cameraSection
                    filesSection
                    agentSection
                }
                Section {
                    Text("Everything stays on your local network. Nothing is sent to the internet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Device Mirroring")
            .sheet(item: $model.pairingTarget) { mac in
                pairingSheet(mac)
            }
        }
    }

    // MARK: Sections

    @ViewBuilder private var macSection: some View {
        if model.isPaired {
            Section("Mac") {
                LabeledContent("Paired with", value: model.macName ?? "Mac")
                HStack {
                    Circle().fill(model.isConnected ? .green : .orange).frame(width: 10, height: 10)
                    Text(model.connectionStatus).font(.callout)
                }
                if !model.isConnected {
                    Button("Connect again") { model.connect() }
                }
                Button("Forget this Mac", role: .destructive) { model.forgetMac() }
            }
        } else {
            Section {
                if model.macs.isEmpty {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Looking for Macs running Device Mirroring on this Wi-Fi.")
                    }
                } else {
                    ForEach(model.macs) { mac in
                        Button {
                            code = ""
                            model.pairingError = nil
                            model.pairingTarget = mac
                        } label: {
                            Label(mac.name, systemImage: "desktopcomputer")
                        }
                    }
                }
                if let error = model.browserError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            } header: {
                Text("Pair with your Mac")
            } footer: {
                Text("On the Mac, open Device Mirroring. Then pick the Mac here and enter the 6-digit code it shows.")
            }
        }
    }

    private var screenSection: some View {
        Section {
            HStack(spacing: 16) {
                BroadcastPicker()
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Share Screen").font(.headline)
                    Text("Tap the button, choose Device Mirroring, then Start Sharing. Stop it from Control Center or the red status pill.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Screen")
        }
    }

    private var cameraSection: some View {
        Section {
            Toggle("Send camera to the Mac", isOn: Binding(get: { model.cameraOn }, set: { model.setCamera($0) }))
                .disabled(!model.isConnected)
            Picker("Camera", selection: Binding(get: { model.cameraPosition }, set: { model.setCameraPosition($0) })) {
                ForEach(CameraStreamer.Position.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            if let error = model.cameraError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("Camera")
        } footer: {
            Text("The camera streams only while this app is open.")
        }
    }

    private var filesSection: some View {
        Section {
            Button("Send Files to Mac", systemImage: "doc") { importingFiles = true }
                .disabled(!model.isConnected)
            PhotosPicker(selection: $pickedPhotos, matching: .any(of: [.images, .videos])) {
                Label("Send Photos to Mac", systemImage: "photo.on.rectangle")
            }
            .disabled(!model.isConnected)
            Toggle("Save received photos and videos to Photos", isOn: Binding(get: { model.saveMediaToPhotos }, set: { model.saveMediaToPhotos = $0 }))
            if let status = model.transferStatus {
                Text(status).font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(model.received.prefix(5)) { file in
                Label(file.name, systemImage: "arrow.down.doc").lineLimit(1)
            }
        } header: {
            Text("Files")
        } footer: {
            Text("Files from the Mac are in the Files app: On My \(model.deviceWord), Device Mirroring, Received. Keep this app open while files are sent.")
        }
        .fileImporter(isPresented: $importingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { Task { await model.send(files: urls, securityScoped: true) } }
        }
        .onChange(of: pickedPhotos) { _, items in
            guard !items.isEmpty else { return }
            pickedPhotos = []
            Task { await sendPhotos(items) }
        }
    }

    /// Copies each picked photo or video to a temporary file (keeps memory low for videos), then sends it.
    private func sendPhotos(_ items: [PhotosPickerItem]) async {
        for item in items {
            do {
                guard let picked = try await item.loadTransferable(type: PickedMedia.self) else { continue }
                await model.send(files: [picked.url], securityScoped: false)
                try? FileManager.default.removeItem(at: picked.url.deletingLastPathComponent())
            } catch {
                model.show(FriendlyError.classify(error, device: model.deviceWord, context: "read photo"))
            }
        }
    }

    private var agentSection: some View {
        Section {
            LabeledContent("\(model.deviceWord) address", value: model.wifiAddress ?? "No Wi-Fi")
        } header: {
            Text("Agent control")
        } footer: {
            Text("AI agents on the Mac control this \(model.deviceWord) through the Agent Bridge (WebDriverAgent), installed from Xcode. See the README on the Mac for the one-time setup.")
        }
    }

    // MARK: Pairing

    private func pairingSheet(_ mac: DiscoveredMac) -> some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        TextField("6-digit code", text: $code)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .font(.title2.monospacedDigit())
                        // The Mac's Copy button plus Universal Clipboard brings the code here.
                        PasteButton(payloadType: String.self) { strings in
                            let digits = String((strings.first ?? "").filter(\.isNumber).prefix(6))
                            Task { @MainActor in code = digits }
                        }
                        .labelStyle(.iconOnly)
                    }
                } header: {
                    Text("Code shown on \(mac.name)")
                }
                if let error = model.pairingError {
                    Text(error).foregroundStyle(.red)
                }
                Button {
                    model.pair(with: mac, code: code)
                } label: {
                    if model.isPairing { ProgressView() } else { Text("Pair") }
                }
                .disabled(Pairing.normalize(code: code).count != 6 || model.isPairing)
            }
            .navigationTitle("Pair")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.pairingTarget = nil } }
            }
        }
        .presentationDetents([.medium])
    }
}

/// The system button that starts the broadcast extension.
struct BroadcastPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 56, height: 56))
        picker.preferredExtension = (Bundle.main.bundleIdentifier ?? "") + ".Broadcast"
        picker.showsMicrophoneButton = false
        Self.tagButton(in: picker)
        // The inner button can be created after layout; tag it again then.
        DispatchQueue.main.async { Self.tagButton(in: picker) }
        return picker
    }

    /// Gives the system button a stable identifier, so the Mac (through the Agent Bridge) can find and tap it.
    static func tagButton(in picker: RPSystemBroadcastPickerView) {
        for case let button as UIButton in picker.subviews {
            button.accessibilityIdentifier = ScreenShareAutomation.pickerIdentifier
            button.accessibilityLabel = "Share Screen"
        }
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) { Self.tagButton(in: uiView) }
}

/// A picked photo or video as a temporary file (with its original name when iPadOS gives one).
struct PickedMedia: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in try copy(received.file) }
        FileRepresentation(importedContentType: .image) { received in try copy(received.file) }
    }

    private static func copy(_ file: URL) throws -> PickedMedia {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(FileNames.sanitize(file.lastPathComponent))
        try FileManager.default.copyItem(at: file, to: dest)
        return PickedMedia(url: dest)
    }
}
