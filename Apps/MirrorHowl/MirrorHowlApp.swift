import PhotosUI
import QuickLook
import ReplayKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import MirrorHowlKit

@main
struct MirrorHowlApp: App {
    @State private var model = PadModel()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Before the first scene, so a notification tap that launches the app reaches it.
        NotificationRouter.shared.start()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
                .task {
                    model.start()
                    NotificationRouter.shared.onShow = { [model] target, open in model.showReceived(target, open: open) }
                    await model.askForNotificationsIfNeverAsked()
                }
                // mirrorhowl://pair links: the Mac's QR code scanned with the Camera app.
                .onOpenURL { url in if let link = PairLink(url: url) { model.openLink(link) } }
                .onChange(of: scenePhase) { _, phase in
                    model.scenePhaseChanged(active: phase == .active, inFront: phase != .background)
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
    @State private var filesExpanded = false
    @State private var confirmForget = false
    @State private var dropTargeted = false
    /// The received file shown in Quick Look (share, open in, save to Photos from there).
    @State private var previewURL: URL?
    /// The pairing sheet shows the code field instead of pairing by approval.
    @State private var useCode = false
    @State private var scanning = false
    @State private var choosingMacForCode = false

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            AppHeader()
            ScrollViewReader { proxy in
            Form {
                if let banner = model.banner { bannerSection(banner) }
                macSection
                if model.isPaired {
                    screenSection
                    cameraSection
                    filesSection
                }
                Section {
                    Link(destination: URL(string: "https://github.com/proSamik/mirror-howl/releases/latest")!) {
                        Label("Get Mirror Howl for Mac", systemImage: "laptopcomputer.and.arrow.down").oneLine()
                    }
                    Link(destination: URL(string: "https://github.com/proSamik/mirror-howl")!) {
                        Label("Source Code on GitHub", systemImage: "chevron.left.forwardslash.chevron.right").oneLine()
                    }
                } header: {
                    Text("Mac App")
                } footer: {
                    Text("Mirror Howl works together with Mirror Howl for Mac. Download it on your Mac from the latest release.")
                }
                Section {} footer: {
                    Text("Everything stays on your local network.")
                        .font(.caption2)
                        .frame(maxWidth: .infinity)
                }
            }
            .contentMargins(.top, 4, for: .scrollContent)
            // A notification was tapped: open Files and bring that item into view.
            .onChange(of: model.focusedReceived) { _, focus in
                guard let focus else { return }
                filesExpanded = true
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    withAnimation { proxy.scrollTo(focus.isEmpty ? "files" : focus, anchor: .center) }
                    try? await Task.sleep(for: .seconds(3))
                    if model.focusedReceived == focus { model.focusedReceived = nil }
                }
            }
            .onChange(of: model.previewRequest) { _, url in
                guard let url else { return }
                previewURL = url
                model.previewRequest = nil
            }
            }
        }
        .background(Color(.systemGroupedBackground))
        // iPad drag and drop: files and photos dropped from other apps go to the Mac.
        .onDrop(of: [.item], isTargeted: $dropTargeted) { providers in
            guard model.sendTarget != nil else { model.show(.macNotFound); return false }
            Task { await model.send(providers: providers) }
            return true
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 16).strokeBorder(Color.accentColor, lineWidth: 3).padding(6).allowsHitTesting(false)
            }
        }
        .quickLookPreview($previewURL)
        .sheet(item: $model.pairingTarget, onDismiss: { if model.isPairing { model.cancelPairing() } }) { mac in
            pairingSheet(mac)
        }
        .fullScreenCover(isPresented: $scanning) {
            NavigationStack {
                QRScanner { link in scanning = false; model.openLink(link) }
                    .ignoresSafeArea()
                    .navigationTitle("Scan the Code on Your Mac")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = false } } }
            }
        }
        // A scanned or opened pairing link: confirm the Mac by name, then pair with its one-time code.
        .alert("Pair with \(model.pendingLink?.name ?? "Mac")?",
               isPresented: Binding(get: { model.pendingLink != nil }, set: { if !$0 { model.pendingLink = nil } }),
               presenting: model.pendingLink) { link in
            Button("Cancel", role: .cancel) { model.pendingLink = nil }
            Button("Pair") {
                model.pendingLink = nil
                startPairing(model.mac(for: link), useCode: true, code: link.code)
            }
        } message: { _ in
            Text(model.isPaired ? "This replaces the Mac this \(model.deviceWord) is paired with now." : "This \(model.deviceWord) and the Mac will connect when both are open on the same Wi-Fi.")
        }
        .alert("Pair with \(model.incomingInvite?.invite.macName ?? "Mac")?",
               isPresented: Binding(get: { model.incomingInvite != nil }, set: { if !$0 { model.answerInvite(allow: false) } }),
               presenting: model.incomingInvite) { _ in
            Button("Don't Allow", role: .cancel) { model.answerInvite(allow: false) }
            Button("Allow") { model.answerInvite(allow: true) }
        } message: { invite in
            Text("Make sure both show \(ApprovalPairing.spaced(invite.number)).")
        }
    }

    // MARK: Sections

    private func bannerSection(_ banner: FriendlyError.Message) -> some View {
        Section {
            HStack(alignment: .top) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 8) {
                    Text(banner.text)
                    switch banner.action {
                    case .openSettings?:
                        Button(FriendlyError.Action.openSettings.title) {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                        .font(.callout.bold())
                        .oneLine()
                    case .tryAgain? where model.isPaired && !model.isConnected:
                        Button(FriendlyError.Action.tryAgain.title) { model.connectAgain() }
                            .buttonStyle(.borderless)
                            .font(.callout.bold())
                            .oneLine()
                    default:
                        EmptyView()
                    }
                }
                Spacer()
                Button { model.banner = nil } label: { Image(systemName: "xmark").foregroundStyle(.secondary) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
            }
        }
    }

    @ViewBuilder private var macSection: some View {
        if model.isPaired {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "laptopcomputer").font(.title2).foregroundStyle(.secondary).frame(width: 34)
                    VStack(alignment: .leading, spacing: 3) {
                        // The Mac's name: whole words only, up to two lines.
                        Text(model.macName ?? "Mac").font(.headline).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            Circle().fill(model.isConnected ? .green : .orange).frame(width: 7, height: 7)
                            Text(model.macStatus)
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Forget", role: .destructive) { confirmForget = true }
                        .buttonStyle(.borderless)
                        .lineLimit(1)
                        .fixedSize()
                }
                .confirmationDialog("Forget \(model.macName ?? "this Mac")?", isPresented: $confirmForget, titleVisibility: .visible) {
                    Button("Forget", role: .destructive) { model.forgetMac() }
                } message: {
                    Text("To use it again, pair with it again.")
                }
                // The banner's Try Again does the same; one button at a time.
                if !model.isConnected, model.banner?.action != .tryAgain {
                    Button("Connect Again") { model.connectAgain() }.oneLine()
                }
            }
        } else {
            Section {
                Button {
                    scanning = true
                } label: {
                    Label("Scan QR Code", systemImage: "qrcode.viewfinder").font(.headline).oneLine().frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .disabled(!QRScanner.isAvailable)
            } footer: {
                Text("On the Mac, open \(AppName.inline()) and click Pair New Device. Scan the code it shows, or tap the Mac below.")
                    .font(.body)
            }
            Section {
                if model.macs.isEmpty {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Looking for Macs running Mirror Howl on this Wi-Fi.")
                    }
                } else {
                    ForEach(model.macs) { mac in
                        Button {
                            startPairing(mac, useCode: false)
                        } label: {
                            Label(mac.name, systemImage: "laptopcomputer")
                        }
                    }
                }
            } header: {
                Text("Macs nearby")
            } footer: {
                Text("Tap your Mac, then check that both show the same number. Or click Pair next to this \(model.deviceWord) on the Mac.")
            }
            Section {
                Button("Enter a Code") {
                    if model.macs.count == 1 { startPairing(model.macs[0], useCode: true) } else { choosingMacForCode = true }
                }
                .oneLine()
                .disabled(model.macs.isEmpty)
                .confirmationDialog("Which Mac?", isPresented: $choosingMacForCode) {
                    ForEach(model.macs) { mac in Button(mac.name) { startPairing(mac, useCode: true) } }
                }
            }
        }
    }

    /// Opens the pairing sheet: by approval right away, or with the code field.
    private func startPairing(_ mac: DiscoveredMac, useCode: Bool, code: String = "") {
        self.code = code
        self.useCode = useCode
        model.pairingTarget = mac
        if !useCode { model.pair(with: mac, code: nil) } else if !code.isEmpty { model.pair(with: mac, code: code) }
    }

    private var screenSection: some View {
        Section {
            Button {
                if model.isSharing { model.stopSharing() } else { model.startSharing() }
            } label: {
                if model.isStartingShare && !model.isSharing {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Sharing") }.oneLine()
                } else {
                    Label(model.isSharing ? "Stop Sharing" : "Start Sharing", systemImage: model.isSharing ? "stop.circle.fill" : "record.circle")
                        .foregroundStyle(model.isSharing ? .red : .accentColor)
                        .oneLine()
                }
            }
            .disabled(model.isStartingShare && !model.isSharing)
            // The system picker stays in the window (it presents the sheet), out of sight; the button above opens it.
            .background(BroadcastPicker().frame(width: 1, height: 1).opacity(0.01).allowsHitTesting(false))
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
            // iPad (and an iPhone build with the multitasking camera entitlement) keeps the camera running in the background.
            Text(AVCaptureSession().isMultitaskingCameraAccessSupported
                 ? "The camera keeps streaming when you switch to another app."
                 : "The camera streams only while this app is open.")
        }
    }

    private var filesSection: some View {
        Section {
            DisclosureGroup(isExpanded: $filesExpanded) {
                // Other devices to send to (through the Mac, or directly when the Mac is away): pick one first.
                let choosing = SendTargets.needsChoice(model.sendTargets)
                if choosing { sendToPicker }
                // A label above two equal buttons on iPhone; one row on iPad. Button text stays on one line.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        Text(choosing ? "Send" : "Send to Mac").font(.subheadline).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                        sendButtons
                    }
                    .frame(minWidth: 520)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(choosing ? "Send" : "Send to Mac").font(.subheadline).foregroundStyle(.secondary)
                        sendButtons
                    }
                }
                .disabled(model.sendTarget == nil)
                Toggle("Save received photos and videos to Photos", isOn: Binding(get: { model.saveMediaToPhotos }, set: { model.saveMediaToPhotos = $0 }))
                if let status = model.transferStatus {
                    Text(status).font(.footnote).foregroundStyle(.secondary)
                }
                if model.notificationsNotAsked { notificationsRow }
                ForEach(model.receivedItems.prefix(10)) { item in
                    ReceivedItemRow(item: item, reuse: { model.reuse(item) }, remove: { model.removeReceivedItem(item) })
                        .id(item.id.uuidString)
                        .listRowBackground(highlight(item.id.uuidString))
                }
                ForEach(model.received.prefix(10)) { file in
                    ReceivedRow(file: file, open: { previewURL = URL(fileURLWithPath: file.path) }, saveToPhotos: { model.saveReceivedToPhotos(file) })
                        .id(file.path)
                        .listRowBackground(highlight(file.path))
                }
            } label: {
                Label("Files", systemImage: "folder")
            }
            .id("files")
        } footer: {
            if filesExpanded {
                Text("Received files are in the Files app: On My \(model.deviceWord), Mirror Howl, Received. Sent while this app is closed, they wait on the Mac for up to 10 minutes.")
            }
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

    /// The row a notification tap pointed at, briefly tinted.
    private func highlight(_ id: String) -> Color? {
        model.focusedReceived == id ? Color.accentColor.opacity(0.15) : nil
    }

    /// Shown if the question on first open was dismissed before iOS recorded an answer (iOS asks only once).
    private var notificationsRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Get a notification when a file, photo, link or text arrives while Mirror Howl is in the background.",
                  systemImage: "bell.badge")
                .font(.footnote)
            Button("Allow Notifications") { Task { await model.askForNotifications() } }
                .buttonStyle(.bordered)
                .oneLine()
        }
    }

    /// "Send to": the Mac and the devices reachable now; the others below it with what to do.
    @ViewBuilder private var sendToPicker: some View {
        let targets = model.sendTargets
        Picker("Send to", selection: Binding(get: { model.sendTarget?.id ?? SendTargets.macId }, set: { model.sendTargetId = $0 })) {
            ForEach(targets.filter(\.isAvailable)) { target in
                Label(target.title, systemImage: target.family?.symbol ?? "laptopcomputer").tag(target.id)
            }
        }
        .pickerStyle(.menu)
        // Devices that can't be reached, and away devices (the Mac holds what goes to them until Mirror Howl opens there).
        ForEach(targets.filter { $0.note != nil && $0.id != SendTargets.macId }) { target in
            Label(target.note ?? "", systemImage: target.family?.symbol ?? "iphone")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// Files and Photos, equal width and height, one line each.
    private var sendButtons: some View {
        HStack(spacing: 10) {
            Button { importingFiles = true } label: {
                Label("Files", systemImage: "doc").oneLine().frame(maxWidth: .infinity, minHeight: 30)
            }
            PhotosPicker(selection: $pickedPhotos, matching: .any(of: [.images, .videos])) {
                Label("Photos", systemImage: "photo").oneLine().frame(maxWidth: .infinity, minHeight: 30)
            }
        }
        .buttonStyle(.bordered)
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

    // MARK: Pairing

    private func pairingSheet(_ mac: DiscoveredMac) -> some View {
        NavigationStack {
            Form {
                if useCode { codeSection(mac) } else { approvalSection(mac) }
                if let error = model.pairingError {
                    Text(error).foregroundStyle(.red)
                }
            }
            .navigationTitle("Pair with \(mac.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.cancelPairing() } }
            }
        }
        .presentationDetents([.medium])
    }

    /// Pairing by approval: the number both screens show, while the Mac's user decides.
    @ViewBuilder private func approvalSection(_ mac: DiscoveredMac) -> some View {
        Section {
            VStack(spacing: 10) {
                if let number = model.approvalNumber {
                    Text("Make sure \(mac.name) shows").font(.body).foregroundStyle(.secondary)
                    Text(ApprovalPairing.spaced(number)).font(.system(size: 40, weight: .semibold, design: .monospaced))
                    Text("Then click Allow on the Mac.").font(.body).foregroundStyle(.secondary)
                } else if model.isPairing {
                    ProgressView()
                    Text("Asking \(mac.name)").font(.body).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            if !model.isPairing {
                Button("Try Again") { model.pair(with: mac, code: nil) }.oneLine()
            }
        }
        Section {
            Button("Enter a Code Instead") {
                model.cancelPairing()
                model.pairingTarget = mac
                useCode = true
            }
            .oneLine()
        }
    }

    /// The fallback: the 6-digit code the Mac shows under Use a Code Instead.
    @ViewBuilder private func codeSection(_ mac: DiscoveredMac) -> some View {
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
        Button {
            model.pair(with: mac, code: code)
        } label: {
            if model.isPairing { ProgressView() } else { Text("Pair") }
        }
        .disabled(Pairing.normalize(code: code).count != 6 || model.isPairing)
    }
}

/// The compact top bar: the app icon and name, content right below (no large title).
struct AppHeader: View {
    var body: some View {
        HStack(spacing: 10) {
            Image(decorative: "AppLogo").resizable().frame(width: 30, height: 30)
            Text("Mirror Howl").font(.headline)
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }
}

/// A received link (Open; web links only) or text (Copy).
struct ReceivedItemRow: View {
    let item: ReceivedShareItem
    let reuse: () -> Void
    let remove: () -> Void

    var body: some View {
        let canOpen = item.kind == .link && ShareItems.webURL(item.text) != nil
        HStack(spacing: 12) {
            Image(systemName: item.kind == .link ? "link" : "text.alignleft").foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.headline).lineLimit(1).truncationMode(.middle)
                Text("From \(item.from)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(canOpen ? "Open" : "Copy", action: reuse).buttonStyle(.bordered).lineLimit(1).fixedSize()
        }
        .contextMenu {
            Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.text }
            Button("Remove from List", systemImage: "trash", role: .destructive, action: remove)
        }
    }
}

/// One received file: tap opens it in Quick Look; drag it to another app (iPad); Show in Files and Save to Photos.
struct ReceivedRow: View {
    let file: ReceivedFileInfo
    let open: () -> Void
    let saveToPhotos: () -> Void

    private var url: URL { URL(fileURLWithPath: file.path) }
    private var isMedia: Bool {
        UTType(filenameExtension: url.pathExtension).map { $0.conforms(to: .image) || $0.conforms(to: .movie) } ?? false
    }

    var body: some View {
        Button(action: open) {
            Label(file.name, systemImage: isMedia ? "photo" : "doc").lineLimit(1).truncationMode(.middle)
        }
        .foregroundStyle(.primary)
        .draggable(url)
        .contextMenu {
            Button("Open", systemImage: "eye", action: open)
            ShareLink(item: url)
            if isMedia { Button("Save to Photos", systemImage: "square.and.arrow.down", action: saveToPhotos) }
            Button("Show in Files", systemImage: "folder") { ReceivedRow.showInFiles(url) }
        }
    }

    /// The Files app at the file's folder (the app's Documents are shared with Files).
    static func showInFiles(_ url: URL) {
        guard let files = URL(string: "shareddocuments://" + url.deletingLastPathComponent().path) else { return }
        UIApplication.shared.open(files)
    }
}

/// The system button that starts the broadcast extension.
struct BroadcastPicker: UIViewRepresentable {
    /// The picker on screen, so the Mac can open it (`open`).
    @MainActor static weak var current: RPSystemBroadcastPickerView?

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 56, height: 56))
        picker.preferredExtension = (Bundle.main.bundleIdentifier ?? "") + ".broadcast"
        picker.showsMicrophoneButton = false
        Self.current = picker
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) { Self.current = uiView }

    /// Opens the system's Start Sharing sheet, as a tap on the button would (asked by the Mac, with the app in front).
    @MainActor static func open() {
        for case let button as UIButton in current?.subviews ?? [] { button.sendActions(for: .touchUpInside) }
    }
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

extension View {
    /// Button text stays on one line at every text size: never broken mid-word or hyphenated; it shrinks a little
    /// instead when space runs out.
    nonisolated func oneLine() -> some View { lineLimit(1).minimumScaleFactor(0.7) }
}
