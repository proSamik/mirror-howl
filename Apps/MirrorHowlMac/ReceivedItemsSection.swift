import AppKit
import SwiftUI
import MirrorHowlKit

/// Links and texts received from devices, in Received Files and Settings, Files. Rows are part of the list's selection
/// (`receivedListEditing`): double-click a link to open it again (web links only), a text to copy it again;
/// right-click or Delete to take them off the list.
struct ReceivedItemsSection: View {
    @Environment(MacModel.self) private var model
    /// nil: from every device.
    var deviceId: String?
    var showsDevice = false
    var now: Date = .now

    var body: some View {
        let items = model.receivedItems.filter { deviceId == nil || $0.deviceId == deviceId }
        if !items.isEmpty {
            Section {
                ForEach(items) { ReceivedItemRow(item: $0, now: now, showsDevice: showsDevice).tag(ReceivedEntry.item($0.id)) }
            } header: {
                HStack {
                    Text("Links and Text")
                    Spacer()
                    Toggle("Open Links", isOn: Binding(get: { model.openReceivedLinks }, set: { model.openReceivedLinks = $0 }))
                        .toggleStyle(.checkbox).controlSize(.small).lineLimit(1).fixedSize()
                        .help("Open received web links in your browser as they arrive")
                }
            }
        }
    }
}

struct ReceivedItemRow: View {
    @Environment(MacModel.self) private var model
    let item: ReceivedShareItem
    var now: Date = .now
    var showsDevice = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.kind == .link ? "link" : "text.alignleft")
                .frame(width: 28, height: 28)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.headline).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.reuse(item) })
        .help(item.kind == .link ? (ShareItems.webURL(item.text) != nil ? "Double-click to open \(item.text)" : "Double-click to copy \(item.text)")
              : "Double-click to copy the text")
    }

    private var detail: String {
        var parts: [String] = []
        if showsDevice { parts.append(item.from) }
        if item.kind == .link, item.title != nil { parts.append(URL(string: item.text)?.host ?? item.text) }
        parts.append(item.receivedAt.formatted(.relative(presentation: .named, unitsStyle: .wide)))
        return parts.joined(separator: ", ")
    }
}
