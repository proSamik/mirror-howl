import AppKit
import QuickLookThumbnailing
import SwiftUI
import MirrorHowlKit

/// Files: what a device sent to this Mac, like the Received list in the phone apps. Files coming in now show their
/// progress; then the device's files, newest first; files received before senders were recorded are under Earlier.
/// Click a file or recording to show it in Finder, double-click to open it; right-click or Delete to take rows off the
/// list. Opened from the strip's "…" menu or Device ▸ Received Files, or with
/// `allDevices` from the device list's Show All (every device's files, each with its sender).
struct ReceivedFilesPanel: View {
    static let windowID = "received-files"
    /// The window value that lists the files from every device.
    static let allDevices = "*"
    @Environment(MacModel.self) private var model
    let deviceId: String?
    @State private var selection: Set<ReceivedEntry> = []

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
            List(selection: $selection) {
                Section {
                    ForEach(incoming) { IncomingRow(item: $0) }
                    if files.isEmpty && incoming.isEmpty {
                        Text("Nothing yet. In \(AppName.inline()) on a device, use Send to Mac.").font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(files) { ReceivedFileRow(file: $0, now: context.date, showsDevice: true, selectable: true).tag(ReceivedEntry.file($0.path)) }
                } header: {
                    ReceivedHeader(title: "Received", files: files, items: model.receivedItems)
                }
                ReceivedItemsSection(showsDevice: true, now: context.date)
                if !model.recordings.isEmpty {
                    Section {
                        ForEach(model.recordings) {
                            ReceivedFileRow(file: $0, now: context.date, showsDevice: true, selectable: true).tag(ReceivedEntry.recording($0.path))
                        }
                    } header: {
                        RecordingsHeader(recordings: model.recordings)
                    }
                }
                if !model.screenshots.isEmpty {
                    Section {
                        ForEach(model.screenshots) {
                            ReceivedFileRow(file: $0, now: context.date, showsDevice: true, selectable: true).tag(ReceivedEntry.screenshot($0.path))
                        }
                    } header: {
                        ScreenshotsHeader(screenshots: model.screenshots)
                    }
                }
            }
            .listStyle(.inset)
            .receivedListEditing(selection: $selection)
        }
    }

    @ViewBuilder private func content(_ device: DeviceController) -> some View {
        let panel = ReceivedOrigins.panel(model.received, deviceId: device.id)
        let incoming = device.transfers.filter { $0.direction == .fromIPad && !$0.done }
        // Redraws every 30 seconds so "1 minute ago" stays true.
        TimelineView(.periodic(from: .now, by: 30)) { context in
            List(selection: $selection) {
                Section {
                    ForEach(incoming) { IncomingRow(item: $0) }
                    if panel.own.isEmpty && incoming.isEmpty {
                        Text("Nothing yet. In \(AppName.inline()) on the \(device.family.name), use Send to Mac.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(panel.own) { ReceivedFileRow(file: $0, now: context.date, selectable: true).tag(ReceivedEntry.file($0.path)) }
                } header: {
                    // Clear takes everything this section lists off it; recordings have their own Clear.
                    ReceivedHeader(title: "Received", files: panel.own + panel.earlier,
                                   items: model.receivedItems.filter { $0.deviceId == device.id })
                }
                ReceivedItemsSection(deviceId: device.id, now: context.date)
                if !panel.earlier.isEmpty {
                    Section("Earlier") {
                        ForEach(panel.earlier) { ReceivedFileRow(file: $0, now: context.date, selectable: true).tag(ReceivedEntry.file($0.path)) }
                    }
                }
                let recordings = model.recordings.filter { $0.deviceId == device.id }
                Section {
                    if recordings.isEmpty {
                        Text("Nothing yet. Click Record in the window's toolbar, or press ⇧⌘R.").font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(recordings) { ReceivedFileRow(file: $0, now: context.date, selectable: true).tag(ReceivedEntry.recording($0.path)) }
                } header: {
                    RecordingsHeader(recordings: recordings)
                }
                let screenshots = model.screenshots.filter { $0.deviceId == device.id }
                if !screenshots.isEmpty {
                    Section {
                        ForEach(screenshots) { ReceivedFileRow(file: $0, now: context.date, selectable: true).tag(ReceivedEntry.screenshot($0.path)) }
                    } header: {
                        ScreenshotsHeader(screenshots: screenshots)
                    }
                }
            }
            .listStyle(.inset)
            .receivedListEditing(selection: $selection)
        }
    }
}

/// A section title with Clear (for the files and links or texts it lists) and Show in Finder for the received folder.
struct ReceivedHeader: View {
    let title: String
    let files: [ReceivedFileInfo]
    let items: [ReceivedShareItem]

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            ClearReceivedButton(files: files, items: items)
            ShowReceivedFolderButton()
        }
        .padding(.bottom, 2)
    }
}

/// The Recordings title with Clear (for the recordings it lists) and Show in Finder for Movies, Mirror Howl.
struct RecordingsHeader: View {
    let recordings: [ReceivedFileInfo]

    var body: some View {
        HStack {
            Text("Recordings")
            Spacer()
            ClearReceivedButton(files: [], items: [], recordings: recordings)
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

/// The Screenshots title with Clear (for the screenshots it lists) and Show in Finder for the Mac's screenshot folder.
/// Only screenshots saved from Mirror Howl are listed; the folder's other screenshots are not.
struct ScreenshotsHeader: View {
    let screenshots: [ReceivedFileInfo]

    var body: some View {
        HStack {
            Text("Screenshots")
            Spacer()
            ClearReceivedButton(files: [], items: [], screenshots: screenshots)
            Button("Show in Finder") { NSWorkspace.shared.open(MacFolders.screenshots()) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .lineLimit(1)
                .fixedSize()
                .help("Opens the Mac's screenshot folder: \(MacFolders.screenshots().lastPathComponent)")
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
    /// In a list with selection (`receivedListEditing`): a click selects the row and shows the file in Finder, a
    /// double-click opens it, the list gives the menu and Delete. Otherwise a click shows the file in Finder.
    var selectable = false
    @State private var thumbnail: NSImage?

    private var url: URL { URL(fileURLWithPath: file.path) }

    var body: some View {
        Group {
            if selectable {
                label
                    .help("Click to show in Finder, double-click to open")
                    .simultaneousGesture(TapGesture(count: 2).onEnded { NSWorkspace.shared.open(url) }
                        .exclusively(before: TapGesture().onEnded { NSWorkspace.shared.activateFileViewerSelecting([url]) }))
            } else {
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { label }
                    .buttonStyle(.plain)
                    .help("Show in Finder")
                    .contextMenu {
                        Button("Open") { NSWorkspace.shared.open(url) }
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
            }
        }
        .padding(.vertical, 2)
        .task(id: file.path) { thumbnail = await Self.thumbnail(for: url) }
    }

    private var label: some View {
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
            // Every file has its own Show in Finder: the file selected in the folder where it is (a screenshot in the
            // Mac's screenshot folder, a received file in Downloads, Mirror Howl, a recording in Movies, Mirror Howl).
            Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                Image(systemName: "magnifyingglass.circle").font(.system(size: 15)).foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Show in Finder: \(url.deletingLastPathComponent().lastPathComponent)")
            .accessibilityLabel("Show \(file.name) in Finder")
        }
        .contentShape(Rectangle())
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

/// The device list's Received files: the latest few from every device with the screenshots saved from Mirror Howl
/// among them (each shows in Finder where it is, the Mac's screenshot folder), Show All for the rest, then the latest
/// recordings. Rows work like the Received Files window (click, double-click, right-click, Delete); Clear takes every
/// received file, recording, link and text off the list.
struct RecentReceivedFiles: View {
    @Environment(MacModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var selection: Set<ReceivedEntry> = []
    static let shown = 5
    /// One row's height in the list (a 32 point icon, two lines).
    static let rowHeight: CGFloat = 44
    static let shownRecordings = 3
    /// The Recordings section title's height in the list.
    static let headerHeight: CGFloat = 30

    var body: some View {
        let files = model.received.sorted { $0.receivedAt > $1.receivedAt }
        // Received files and saved screenshots, newest first: a screenshot is tagged as one so the list's menu and
        // Delete treat it as a screenshot.
        let shotPaths = Set(model.screenshots.map(\.path))
        let recent = (model.received + model.screenshots).sorted { $0.receivedAt > $1.receivedAt }
        let incoming = model.devices.flatMap(\.transfers).filter { $0.direction == .fromIPad && !$0.done }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Received files").font(.headline)
                Spacer()
                if recent.count > Self.shown {
                    Button("Show All") { openWindow(id: ReceivedFilesPanel.windowID, value: ReceivedFilesPanel.allDevices) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .lineLimit(1)
                        .fixedSize()
                }
                ClearReceivedButton(files: files, items: model.receivedItems, recordings: model.recordings, screenshots: model.screenshots)
                ShowReceivedFolderButton()
            }
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(incoming) { IncomingRow(item: $0) }
                    if recent.isEmpty && incoming.isEmpty {
                        Text("Files and photos you send to this Mac from a device, and screenshots you save, show here.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    let shown = Array(recent.prefix(Self.shown))
                    let movies = Array(model.recordings.prefix(Self.shownRecordings))
                    if !shown.isEmpty || !movies.isEmpty {
                        // A list (not a stack) so rows can be selected and deleted with the Delete key; it is as tall
                        // as its rows and the window scrolls.
                        List(selection: $selection) {
                            ForEach(shown) {
                                ReceivedFileRow(file: $0, now: context.date, showsDevice: true, selectable: true)
                                    .tag(shotPaths.contains($0.path) ? ReceivedEntry.screenshot($0.path) : ReceivedEntry.file($0.path))
                            }
                            if !movies.isEmpty {
                                Section {
                                    ForEach(movies) {
                                        ReceivedFileRow(file: $0, now: context.date, showsDevice: true, selectable: true).tag(ReceivedEntry.recording($0.path))
                                    }
                                } header: {
                                    Text("Recordings").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                }
                            }
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .scrollDisabled(true)
                        .environment(\.defaultMinListRowHeight, Self.rowHeight)
                        .frame(height: CGFloat(shown.count + movies.count) * Self.rowHeight + (movies.isEmpty ? 0 : Self.headerHeight))
                        .receivedListEditing(selection: $selection)
                    }
                }
            }
        }
    }
}
