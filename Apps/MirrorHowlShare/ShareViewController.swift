import Network
import SwiftUI
import UIKit
import MirrorHowlKit

/// Share → Mirror Howl, in Photos, Files and any app: sends the shared items to the paired Mac.
///
/// Design: the extension reads the pairing token from the App Group and opens its own short connection to the Mac
/// (role `share`, files only), next to the app's. iOS gives extensions no reliable way to wake the app, and this works
/// whether the app is open, in the background or not running. The Mac saves the files in ~/Downloads/Mirror Howl.
final class ShareViewController: UIViewController {
    private let state = ShareState()
    private var work: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: ShareView(state: state, done: { [weak self] in self?.finish() }))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        work = Task { await state.send(providers) }
    }

    /// Gone without Done or Cancel (the sheet was swiped away): nothing more is sent from this share.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        work?.cancel()
        state.cancel()
    }

    private func finish() {
        work?.cancel()
        state.cancel()
        extensionContext?.completeRequest(returningItems: nil)
    }
}

@MainActor
@Observable
final class ShareState {
    var title = "Sending to your Mac"
    var detail = ""
    var progress: Double = 0
    var finished = false
    var failed = false
    /// "Send to": shown only when there is somewhere else than the Mac to send to. A new one for every share, so it
    /// starts on the Mac (never on an earlier share's device), and it sends only on Send, to the row shown checked.
    var choosing = false
    private(set) var choice = SendChoice()
    /// Cancel, Done or the sheet went away: nothing more goes out.
    private var cancelled = false

    func pick(_ id: String) {
        choice.pick(id)
    }

    private let settings = SharedSettings()
    private let uploader = FileUploader()
    private var client: MirrorClient?
    private var macConnected = false
    private var macPeers: [PeerInfo] = []
    private var direct: [String: NWEndpoint] = [:]
    private let browser = PeerBrowser()
    private var waiting: CheckedContinuation<SendTarget?, Never>?

    func send(_ providers: [NSItemProvider]) async {
        guard let token = settings.token, settings.isPaired else {
            return fail("Pair with your Mac first: open Mirror Howl and enter the code shown on the Mac.")
        }
        let macName = settings.macName ?? "your Mac"
        let credentials = settings.peerCredentials
        title = "Sending to \(macName)"
        detail = "Preparing"
        // Other paired devices on the network, in case the Mac is not reachable.
        if !credentials.isEmpty {
            let ownId = settings.deviceId
            browser.onChange = { [weak self] found in
                Task { @MainActor in
                    guard let self else { return }
                    self.direct = found.filter { $0.key != ownId }
                    self.refreshTargets()
                }
            }
            browser.start()
        }
        defer { browser.stop() }
        // Links (Safari, Chrome) and text (Notes) go as they are, like AirDrop; everything else as files.
        let (fileProviders, texts) = await SharedItems.split(providers)
        let urls = await SharedItems.load(fileProviders)
        defer { SharedItems.cleanUp(urls) }
        items = texts.map { ShareItems.make(itemId: 0, text: $0) }
        guard !urls.isEmpty || !items.isEmpty else { return fail("Nothing here can be sent.") }

        detail = "Connecting"
        let client = MirrorClient(opening: .hello(Hello(deviceId: settings.deviceId, deviceName: settings.deviceName, token: token, role: .share,
                                                        features: [MirrorProtocol.featurePeers, MirrorProtocol.featureItems, MirrorProtocol.featureHold])))
        self.client = client
        let uploader = self.uploader
        client.onFrame = { [weak self] frame in
            if uploader.handle(frame) { return }
            guard frame.type == .peerList, let list = try? frame.decodeJSON(PeerList.self) else { return }
            Task { @MainActor in self?.macPeers = list.peers; self?.refreshTargets() }
        }
        // With other devices to fall back on, give up on the Mac sooner.
        let problem = await connect(client, timeout: credentials.isEmpty ? 10 : 4)
        macConnected = problem == nil
        if macConnected { try? await Task.sleep(for: .milliseconds(300)) } // the peer list follows the hello's answer
        refreshTargets()

        // With only the Mac to send to, it goes there at once (no sheet); otherwise only on Send.
        var target = choice.selected
        if SendTargets.needsChoice(choice.targets) {
            choosing = true
            title = "Send to"
            detail = summary(urls)
            target = await withCheckedContinuation { waiting = $0 }
            choosing = false
            guard target != nil, !cancelled else { return }
        } else if !macConnected {
            return fail(FriendlyError.message(problem ?? .macNotFound, mac: settings.macName).text)
        }
        guard let target else { return fail(FriendlyError.message(.macNotFound, mac: settings.macName).text) }
        guard !cancelled else { return }

        switch target.route {
        case .direct(let id):
            client.close(reason: "Sending to another device directly.")
            await sendDirect(urls, to: id)
        case .relay(let id):
            await sendThroughMac(urls, client: client, to: id, name: target.title)
        default:
            await sendThroughMac(urls, client: client, to: nil, name: macName)
        }
    }

    /// Links and texts to send, after the files.
    private var items: [ShareItem] = []

    private func summary(_ urls: [URL]) -> String {
        if urls.isEmpty, items.count == 1 { return ShareItems.headline(items[0].kind, text: items[0].text, title: nil) }
        if items.isEmpty { return urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) files" }
        return "\(urls.count + items.count) items"
    }

    /// The Mac holds a link or text for the target until its app opens (it is away).
    private var heldForLater = false

    /// Sends the links and texts; nil when all arrived, else why not.
    private func sendItems(to relay: String?, from me: (id: String, name: String)?, name: String,
                           via: @escaping (Frame) async throws -> Void) async -> String? {
        for var item in items {
            guard !cancelled else { return "Sending was cancelled." }
            item.to = relay
            item.from = me?.id
            item.fromName = me?.name
            detail = ShareItems.headline(item.kind, text: item.text, title: nil)
            do {
                let ack = try await uploader.send(item, via: via, confirmer: name)
                if !ack.ok { return ack.error ?? "\(name) did not take it." }
                if ack.held == true { heldForLater = true } // the Mac holds it until Mirror Howl opens there
            } catch {
                return error.localizedDescription
            }
        }
        return nil
    }

    private func refreshTargets() {
        // A device the person picked stays picked; otherwise the default (the Mac once it is connected).
        choice.update(SendTargets.list(macName: settings.macName ?? "Mac", macConnected: macConnected, macPeers: macPeers,
                                       credentials: settings.peerCredentials, reachable: Set(direct.keys)))
    }

    /// The Send button of the picker, drawn while `shownId` was checked: sends there, once, and only if that row is
    /// still the one checked.
    func choose(shownId: String) {
        guard let waiting, !cancelled, let target = choice.confirm(shownId: shownId) else { return }
        self.waiting = nil
        waiting.resume(returning: target)
    }

    private func sendThroughMac(_ urls: [URL], client: MirrorClient, to relay: String?, name: String) async {
        title = "Sending to \(name)"
        for (i, url) in urls.enumerated() {
            guard !cancelled else { return }
            detail = urls.count == 1 ? url.lastPathComponent : "\(i + 1) of \(urls.count): \(url.lastPathComponent)"
            do {
                let ack = try await uploader.send(url, over: client, to: relay, progress: { percent in
                    self.progress = (Double(i) + Double(percent) / 100) / Double(urls.count)
                }, waiting: { self.detail = $0 }) // the target is away: the Mac holds the file until it opens Mirror Howl
                if !ack.ok { return fail(ack.error ?? "\(name) could not save \(url.lastPathComponent).") }
            } catch {
                return fail(FriendlyError.text(for: error, device: settings.family.name, context: "send \(url.lastPathComponent)"))
            }
        }
        if !items.isEmpty {
            guard client.macFeatures.contains(MirrorProtocol.featureItems) else { return fail("Update Mirror Howl on the Mac to send links and text.") }
            if let problem = await sendItems(to: relay, from: nil, name: name, via: { try await client.sendAsync($0) }) { return fail(problem) }
        }
        client.close(reason: "Sent.")
        done(to: name, detail: relay == nil ? (urls.isEmpty ? "\(summary(urls)), on the Mac." : "\(summary(urls)), in Downloads, Mirror Howl.")
                                            : heldForLater ? HoldNotices.heldItem(name) : "\(summary(urls)), delivered to \(name).")
    }

    private func sendDirect(_ urls: [URL], to id: String) async {
        guard let credential = settings.peerCredentials.first(where: { $0.id == id }), let endpoint = direct[id] else {
            return fail("That device is not on the network now.")
        }
        title = "Sending to \(credential.name)"
        detail = "Connecting"
        let me = (id: settings.deviceId, name: settings.deviceName)
        let uploader = self.uploader
        let session: PeerSession
        do {
            session = try await PeerSession.connect(to: endpoint, credential: credential, me: me,
                                                    onFrame: { _, frame in _ = uploader.handle(frame) }, onClose: { _ in })
        } catch {
            return fail("Could not reach \(credential.name): \(error.localizedDescription)")
        }
        defer { session.close() }
        for (i, url) in urls.enumerated() {
            guard !cancelled else { return }
            detail = urls.count == 1 ? url.lastPathComponent : "\(i + 1) of \(urls.count): \(url.lastPathComponent)"
            do {
                let ack = try await uploader.send(url, over: session, from: me) { percent in
                    self.progress = (Double(i) + Double(percent) / 100) / Double(urls.count)
                }
                if !ack.ok { return fail(ack.error ?? "\(credential.name) could not save \(url.lastPathComponent).") }
            } catch {
                return fail("Could not send \(url.lastPathComponent) to \(credential.name): \(error.localizedDescription)")
            }
        }
        if let problem = await sendItems(to: nil, from: me, name: credential.name, via: { try await session.sendAsync($0) }) { return fail(problem) }
        done(to: credential.name, detail: "\(summary(urls)), delivered to \(credential.name).")
    }

    private func done(to name: String, detail: String) {
        progress = 1
        finished = true
        title = "Sent to \(name)"
        self.detail = detail
    }

    /// Connects; nil when connected, else why not (Local Network only when iOS said it blocked the connection).
    private func connect(_ client: MirrorClient, timeout: Double) async -> FriendlyError.Kind? {
        let ready = AsyncStream<FriendlyError.Kind?> { cont in
            client.onStateChange = { state in
                switch state {
                case .ready: cont.yield(nil); cont.finish()
                case .failed(let kind): cont.yield(kind); cont.finish()
                case .closed: cont.yield(.macNotFound); cont.finish()
                default: break
                }
            }
            Task { try? await Task.sleep(for: .seconds(timeout)); cont.yield(.macNotFound); cont.finish() }
        }
        client.connect(to: settings.macEndpoints())
        for await problem in ready { return problem }
        return .macNotFound
    }

    private func fail(_ message: String) {
        client?.close()
        choosing = false
        failed = true
        finished = true
        title = "Not sent"
        detail = message
    }

    func cancel() {
        cancelled = true
        waiting?.resume(returning: nil)
        waiting = nil
        if !finished { client?.close(reason: "Sending was cancelled.") }
    }
}

struct ShareView: View {
    let state: ShareState
    let done: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                Image(decorative: "AppLogo").resizable().frame(width: 30, height: 30)
                Text("Mirror Howl").font(.headline)
                Spacer()
                Button(state.finished ? "Done" : "Cancel", action: done).bold(state.finished)
            }
            if state.choosing {
                chooser
            } else {
                status
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        // Close by itself shortly after a successful send.
        .task(id: state.finished) {
            guard state.finished, !state.failed else { return }
            // Long enough to read where it went ("Sent to realme").
            try? await Task.sleep(for: .seconds(2))
            done()
        }
    }

    /// "Send to": the Mac first, then the other devices; ones that can't be reached now are greyed out with what to do.
    private var chooser: some View {
        VStack(spacing: 12) {
            Text(state.title).font(.title3.weight(.semibold))
            Text(state.detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            List(state.choice.targets) { target in
                Button {
                    state.pick(target.id)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: target.family?.symbol ?? "laptopcomputer").frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(target.title).lineLimit(1)
                            if let note = target.note { Text(note).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if target.id == state.choice.selected?.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!target.isAvailable)
                .opacity(target.isAvailable ? 1 : 0.5)
            }
            .listStyle(.insetGrouped)
            // Names the device it sends to, and sends only there: the row checked when this was drawn.
            let shown = state.choice.selected
            Button {
                if let shown { state.choose(shownId: shown.id) }
            } label: {
                Text(shown.map { "Send to \($0.title)" } ?? "Send").lineLimit(1).frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .disabled(shown == nil)
        }
    }

    private var status: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: state.failed ? "exclamationmark.circle" : (state.finished ? "checkmark.circle" : "laptopcomputer"))
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(state.failed ? .orange : (state.finished ? .green : .secondary))
            Text(state.title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            Text(state.detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(3)
            if !state.finished { ProgressView(value: state.progress).frame(maxWidth: 260) }
            Spacer()
        }
    }
}
