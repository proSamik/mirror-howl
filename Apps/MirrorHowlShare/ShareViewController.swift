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

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: ShareView(state: state, done: { [weak self] in self?.finish() }))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        Task { await state.send(providers) }
    }

    private func finish() {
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

    private let settings = SharedSettings()
    private let uploader = FileUploader()
    private var client: MirrorClient?

    func send(_ providers: [NSItemProvider]) async {
        guard let token = settings.token, settings.isPaired else {
            return fail("Pair with your Mac first: open Mirror Howl and enter the code shown on the Mac.")
        }
        title = "Sending to \(settings.macName ?? "your Mac")"
        detail = "Preparing"
        let urls = await SharedItems.load(providers)
        defer { SharedItems.cleanUp(urls) }
        guard !urls.isEmpty else { return fail("Nothing here can be sent as a file.") }

        detail = "Connecting"
        let client = MirrorClient(opening: .hello(Hello(deviceId: settings.deviceId, deviceName: settings.deviceName, token: token, role: .share)))
        self.client = client
        let uploader = self.uploader
        client.onFrame = { frame in _ = uploader.handle(frame) }
        if let problem = await connect(client) { return fail(FriendlyError.message(problem, mac: settings.macName).text) }

        for (i, url) in urls.enumerated() {
            detail = urls.count == 1 ? url.lastPathComponent : "\(i + 1) of \(urls.count): \(url.lastPathComponent)"
            do {
                let ack = try await uploader.send(url, over: client) { percent in
                    self.progress = (Double(i) + Double(percent) / 100) / Double(urls.count)
                }
                if !ack.ok { return fail(ack.error ?? "The Mac could not save \(url.lastPathComponent).") }
            } catch {
                return fail(FriendlyError.text(for: error, device: settings.family.name, context: "send \(url.lastPathComponent)"))
            }
        }
        client.close(reason: "Sent.")
        progress = 1
        finished = true
        title = "Sent to \(settings.macName ?? "your Mac")"
        detail = "In Downloads, Mirror Howl."
    }

    /// Waits up to 10 s for the Mac to accept the connection.
    /// Connects; nil when connected, else why not (Local Network only when iOS said it blocked the connection).
    private func connect(_ client: MirrorClient) async -> FriendlyError.Kind? {
        let ready = AsyncStream<FriendlyError.Kind?> { cont in
            client.onStateChange = { state in
                switch state {
                case .ready: cont.yield(nil); cont.finish()
                case .failed(let kind): cont.yield(kind); cont.finish()
                case .closed: cont.yield(.macNotFound); cont.finish()
                default: break
                }
            }
            Task { try? await Task.sleep(for: .seconds(10)); cont.yield(.macNotFound); cont.finish() }
        }
        client.connect(to: settings.macEndpoints())
        for await problem in ready { return problem }
        return .macNotFound
    }

    private func fail(_ message: String) {
        client?.close()
        failed = true
        finished = true
        title = "Not sent"
        detail = message
    }

    func cancel() {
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
            Spacer()
            Image(systemName: state.failed ? "exclamationmark.circle" : (state.finished ? "checkmark.circle" : "laptopcomputer"))
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(state.failed ? .orange : (state.finished ? .green : .secondary))
            Text(state.title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            Text(state.detail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(3)
            if !state.finished { ProgressView(value: state.progress).frame(maxWidth: 260) }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        // Close by itself shortly after a successful send.
        .task(id: state.finished) {
            guard state.finished, !state.failed else { return }
            try? await Task.sleep(for: .seconds(1.2))
            done()
        }
    }
}
