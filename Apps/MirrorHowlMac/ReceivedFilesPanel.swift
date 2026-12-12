import AppKit
import QuickLookThumbnailing
import SwiftUI
import MirrorHowlKit

/// Files: what a device sent to this Mac, like the Received list in the phone apps. Files coming in now show their
/// progress; then the device's files, newest first; files received before senders were recorded are under Earlier.
/// Click a file to show it in Finder. Opened from the strip's "…" menu or Device ▸ Received Files, or with
/// `allDevices` from the device list's Show All (every device's files, each with its sender).
struct ReceivedFilesPanel: View {
    static let windowID = "received-files"
    /// The window value that lists the files from every device.
    static let allDevices = "*"
    @Environment(MacModel.self) private var model
    let deviceId: String?

    var body: some View {
        let all = deviceId == Self.allDevices
        let device = all ? nil : deviceId.flatMap { model.device($0) } ?? model.selectedDevice
        Group {
            if all {
                allContent
            } else if let device {
                content(device)
            } else {
                ContentUnavailableView("No device", systemImage: "folder", description: Text("Connect a device first."))
            }
        }
        .frame(width: 360)
        .frame(minHeight: 260, idealHeight: 480)
        .navigationTitle(all ? "Received Files" : device.map { "Files from \($0.name)" } ?? "Files")
    }

    private var allContent: some View {
        let incoming = model.devices.flatMap(\.transfers).filter { $0.direction == .fromIPad && !$0.done }
        let files = model.received.sorted { $0.receivedAt > $1.receivedAt }
        return TimelineView(.periodic(from: .now, by: 30)) { context in
            List {
                Section {
                    ForEach(incoming) { IncomingRow(item: $0) }
                    if files.isEmpty && incoming.isEmpty {
                        Text("Nothing yet. In \(AppName.inline()) on a device, use Send to Mac.").font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(files) { ReceivedFileRow(file: $0, now: context.date, showsDevice: true) }
                } header: {
                    ReceivedHeader(title: "Received")
                }
                ReceivedItemsSection(showsDevice: true, now: context.date)
                if !model.recordings.isEmpty {
                    Section {
                        ForEach(model.recordings) { ReceivedFileRow(file: $0, now: context.date, showsDevice: true) }
                    } header: {
                        RecordingsHeader()
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    @ViewBuilder private func content(_ device: DeviceController) -> some View {
        let panel = ReceivedOrigins.panel(model.received, deviceId: device.id)
        let incoming = device.transfers.filter { $0.direction == .fromIPad && !$0.done }
        // Redraws every 30 seconds so "1 minute ago" stays true.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            List {
                Section {
                    ForEach(incoming) { IncomingRow(item: $0) }
                    if panel.own.isEmpty && incoming.isEmpty {
                        Text("Nothing yet. In \(AppName.inline()) on the \(device.family.name), use Send to Mac.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(panel.own) { ReceivedFileRow(file: $0, now: context.date) }
                } header: {
                    ReceivedHeader(title: "Received")
                }
                ReceivedItemsSection(deviceId: device.id, now: context.date)
                if !panel.earlier.isEmpty {
                    Section("Earlier") {
                        ForEach(panel.earlier) { ReceivedFileRow(file: $0, now: context.date) }
                    }
                }
                let recordings = model.recordings.filter { $0.deviceId == device.id }
                Section {
                    if recordings.isEmpty {
                        Text("Nothing yet. Click Record in the window's toolbar, or press ⇧⌘R.").font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(recordings) { ReceivedFileRow(file: $0, now: context.date) }
                } header: {
                    RecordingsHeader()
                }
            }
            .listStyle(.inset)
        }
    }
}

/// A section title with a Show in Finder button for the received folder.
struct ReceivedHeader: View {
    let title: String

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            ShowReceivedFolderButton()
        }
        .padding(.bottom, 2)
    }
}

/// The Recordings title with a Show in Finder button for Movies, Mirror Howl.
struct RecordingsHeader: View {
    var body: some View {
        HStack {
            Text("Recordings")
            Spacer()
            Button("Show in Finder") {
                let folder = RecordingNames.folder()
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                NSWorkspace.shared.open(folder)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .lineLimit(1)
            .fixedSize()
            .help("Opens the folder: Movies, Mirror Howl")
        }
        .padding(.bottom, 2)
    }
}

/// Opens Downloads, Mirror Howl in Finder.
struct ShowReceivedFolderButton: View {
    var body: some View {
        Button("Show in Finder") { if let folder = try? MacFolders.received() { NSWorkspace.shared.open(folder) } }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .lineLimit(1)
            .fixedSize()
            .help("Opens the folder: Downloads, Mirror Howl")
    }
}

/// One file coming in now: its name and a progress bar.
struct IncomingRow: View {
    let item: TransferItem

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle")
                .font(.system(size: 18))
                .foregroundStyle(.tint)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                ProgressView(value: item.progress).controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }
}

/// One received file: thumbnail or icon, name, size and age. Click shows it in Finder.
struct ReceivedFileRow: View {
    let file: ReceivedFileInfo
    var now: Date = .now
    /// Also says which device sent it (lists with every device's files).
    var showsDevice = false
    @State private var thumbnail: NSImage?

    private var url: URL { URL(fileURLWithPath: file.path) }

    var body: some View {
        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
            HStack(spacing: 10) {
                Image(nsImage: thumbnail ?? NSWorkspace.shared.icon(forFile: file.path))
                    .resizable()
                    .aspectRatio(contentMode: thumbnail == nil ? .fit : .fill)
                    .frame(width: 32, height: 32)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name).lineLimit(1).truncationMode(.middle)
                    Text(Self.detail(file, now: now, showsDevice: showsDevice)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 2)
        .help("Show in Finder")
        .contextMenu {
            Button("Open") { NSWorkspace.shared.open(url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        .task(id: file.path) { thumbnail = await Self.thumbnail(for: url) }
    }

    /// "1.2 MB, 1 minute ago", with "from iPad" first when asked and known.
    static func detail(_ file: ReceivedFileInfo, now: Date, showsDevice: Bool = false) -> String {
        var parts: [String] = []
        if showsDevice, !file.from.isEmpty { parts.append(file.from) }
        parts.append(file.size.formatted(.byteCount(style: .file)))
        if file.receivedAt > .distantPast {
            parts.append(now.timeIntervalSince(file.receivedAt) < 60 ? "just now"
                         : file.receivedAt.formatted(.relative(presentation: .numeric, unitsStyle: .wide)))
        }
        return parts.joined(separator: ", ")
    }

    /// A picture of the file for photos and videos (Quick Look); nil for others, which show their Finder icon.
    private static func thumbnail(for url: URL) async -> NSImage? {
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 64, height: 64), scale: 2, representationTypes: .thumbnail)
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
    }
}

/// Device ▸ Received Files and the strip's "…" menu.
struct OpenReceivedFilesButton: View {
    @Environment(\.openWindow) private var openWindow
    let device: DeviceController?

    var body: some View {
        Button("Received Files…") { if let device { openWindow(id: ReceivedFilesPanel.windowID, value: device.id) } }
            .disabled(device == nil)
    }
}

/// The device list's Received files: the latest few from every device, Show All for the rest.
struct RecentReceivedFiles: View {
    @Environment(MacModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    static let shown = 5

    var body: some View {
        let files = model.received.sorted { $0.receivedAt > $1.receivedAt }
        let incoming = model.devices.flatMap(\.transfers).filter { $0.direction == .fromIPad && !$0.done }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Received files").font(.headline)
                Spacer()
                if files.count > Self.shown {
                    Button("Show All") { openWindow(id: ReceivedFilesPanel.windowID, value: ReceivedFilesPanel.allDevices) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .lineLimit(1)
                        .fixedSize()
                }
                ShowReceivedFolderButton()
            }
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(incoming) { IncomingRow(item: $0) }
                    if files.isEmpty && incoming.isEmpty {
                        Text("Files and photos you send to this Mac from a device show here.").font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(files.prefix(Self.shown)) { ReceivedFileRow(file: $0, now: context.date, showsDevice: true) }
                    if !model.recordings.isEmpty {
                        Text("Recordings").font(.subheadline.weight(.semibold)).padding(.top, 6)
                        ForEach(model.recordings.prefix(3)) { ReceivedFileRow(file: $0, now: context.date, showsDevice: true) }
                    }
                }
            }
        }
    }
}
