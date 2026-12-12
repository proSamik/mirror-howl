import AppKit
import SwiftUI
import MirrorHowlKit

/// Removing from the Received lists, the same in the device list, the Received Files windows and Settings, Files:
/// right-click a row (or a selection) for Remove from List and Move to Trash, press Delete to take the selected rows
/// off the list, double-click (or Return) to show a file in Finder or open a link again. The lists all read the
/// model, so a change shows in every one at once.
struct ReceivedListEditing: ViewModifier {
    @Environment(MacModel.self) private var model
    @Binding var selection: Set<ReceivedEntry>
    /// Files waiting for "Move to Trash" to be confirmed.
    @State private var trashing: [ReceivedFileInfo] = []

    func body(content: Content) -> some View {
        content
            .contextMenu(forSelectionType: ReceivedEntry.self) { entries in
                menu(entries)
            } primaryAction: { entries in
                open(entries)
            }
            .onDeleteCommand { removeSelection() }
            .confirmationDialog(ReceivedClearText.trashQuestion(files: trashing.count),
                                isPresented: Binding(get: { !trashing.isEmpty }, set: { if !$0 { trashing = [] } }),
                                titleVisibility: .visible) {
                Button("Move to Trash", role: .destructive) {
                    let files = trashing
                    trashing = []
                    model.trash(files)
                    selection.subtract(files.map { .file($0.path) })
                }
            } message: {
                Text("You can put them back from the Trash in Finder.")
            }
    }

    private func files(_ entries: Set<ReceivedEntry>) -> [ReceivedFileInfo] {
        let paths = Set(entries.compactMap { if case .file(let p) = $0 { p } else { nil } })
        return model.received.filter { paths.contains($0.path) }
    }

    private func items(_ entries: Set<ReceivedEntry>) -> [ReceivedShareItem] {
        let ids = Set(entries.compactMap { if case .item(let id) = $0 { id } else { nil } })
        return model.receivedItems.filter { ids.contains($0.id) }
    }

    @ViewBuilder private func menu(_ entries: Set<ReceivedEntry>) -> some View {
        let files = files(entries)
        let items = items(entries)
        if files.count == 1, items.isEmpty, let file = files.first {
            Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: file.path)) }
        }
        if !files.isEmpty, items.isEmpty {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(files.map { URL(fileURLWithPath: $0.path) }) }
        }
        if items.count == 1, files.isEmpty, let item = items.first {
            if item.kind == .link, ShareItems.webURL(item.text) != nil { Button("Open Link") { model.reuse(item) } }
            Button(item.kind == .link ? "Copy Link" : "Copy Text") { model.copy(item.text) }
        }
        if !files.isEmpty || !items.isEmpty {
            Divider()
            Button("Remove from List") { model.removeFromList(entries); selection.subtract(entries) }
            if !files.isEmpty {
                Button("Move to Trash…") { trashing = files }
            }
        }
    }

    private func open(_ entries: Set<ReceivedEntry>) {
        let files = files(entries)
        if !files.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(files.map { URL(fileURLWithPath: $0.path) }) }
        for item in items(entries) { model.reuse(item) }
    }

    private func removeSelection() {
        guard !selection.isEmpty else { return }
        model.removeFromList(selection)
        selection = []
    }
}

extension View {
    /// Right-click, Delete and double-click for a Received list whose rows are tagged with `ReceivedEntry`.
    func receivedListEditing(selection: Binding<Set<ReceivedEntry>>) -> some View {
        modifier(ReceivedListEditing(selection: selection))
    }
}

/// Clear for a Received list: asks "Remove 3 files from the list? The files stay in Finder." with Remove from List,
/// or Move to Trash for the files (links and texts come off the list either way).
struct ClearReceivedButton: View {
    @Environment(MacModel.self) private var model
    let files: [ReceivedFileInfo]
    let items: [ReceivedShareItem]
    @State private var asking = false

    var body: some View {
        Button("Clear") { asking = true }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .lineLimit(1)
            .fixedSize()
            .disabled(files.isEmpty && items.isEmpty)
            .help("Removes these from the list. The files stay in Finder unless you choose Move to Trash.")
            .confirmationDialog(question, isPresented: $asking, titleVisibility: .visible) {
                Button("Remove from List") { clear(trash: false) }
                if !files.isEmpty {
                    Button("Move to Trash", role: .destructive) { clear(trash: true) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                if let message = ReceivedClearText.message(files: files.count) { Text(message) }
            }
    }

    private var question: String {
        ReceivedClearText.question(files: files.count, links: items.filter { $0.kind == .link }.count,
                                   texts: items.filter { $0.kind == .text }.count)
    }

    private func clear(trash: Bool) {
        if trash { model.trash(files) } else { model.removeFromRecent(files) }
        model.removeReceivedItems(Set(items.map(\.id)))
    }
}
