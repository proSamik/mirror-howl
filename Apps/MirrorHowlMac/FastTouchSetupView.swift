import SwiftUI
import MirrorHowlKit

/// What devicectl says about one paired device: whether it is paired with this Mac, Developer Mode and its OS.
struct DeveloperDeviceFacts: Sendable, Equatable {
    var udid: String
    var model: String
    var name: String
    var paired: Bool
    var developerMode: FastTouchFacts.DeveloperMode
    var osVersion: String?
}

extension DeviceDirectory {
    /// Every device devicectl knows (`xcrun devicectl list devices`), with pairing, Developer Mode and OS version.
    /// Nil when devicectl itself failed.
    static func developerFacts() async -> [DeveloperDeviceFacts]? {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("devicectl-setup-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        let status: Int32 = await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            p.arguments = ["devicectl", "list", "devices", "--json-output", out.path, "--quiet"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.terminationHandler = { cont.resume(returning: $0.terminationStatus) }
            do { try p.run() } catch { cont.resume(returning: -1) }
        }
        guard status == 0, let data = try? Data(contentsOf: out), let json = try? JSONValue.decode(data) else { return nil }
        return (json["result"]?["devices"]?.arrayValue ?? []).compactMap { d in
            guard let udid = d["hardwareProperties"]?["udid"]?.stringValue else { return nil }
            let mode: FastTouchFacts.DeveloperMode = switch d["deviceProperties"]?["developerModeStatus"]?.stringValue ?? "" {
            case "enabled": .on
            case "disabled": .off
            default: .unknown
            }
            return DeveloperDeviceFacts(udid: udid, model: d["hardwareProperties"]?["productType"]?.stringValue ?? "",
                                        name: d["deviceProperties"]?["name"]?.stringValue ?? "",
                                        paired: d["connectionProperties"]?["pairingState"]?.stringValue == "paired",
                                        developerMode: mode,
                                        osVersion: d["deviceProperties"]?["osVersionNumber"]?.stringValue)
        }
    }
}

/// The Set Up Fast Touch checklist's live data for each connected iPhone and iPad: devicectl's facts plus fast touch's
/// own state. Read by the mirror window's banner, the checklist, Settings, Control, and the agent tools' errors.
@MainActor
@Observable
final class FastTouchSetupStore {
    static let shared = FastTouchSetupStore()

    private struct Checked { var facts: DeveloperDeviceFacts?; var at: Date }
    private var checked: [String: Checked] = [:]
    /// Banners the user closed, by device id, until the app quits.
    var hiddenBanners: Set<String> = []
    @ObservationIgnored private var inFlight: [String: Task<Void, Never>] = [:]

    /// `defaults write <bundle id> DMFastTouchSetupTest devmode` (or pair, os, ready, comma separated) forces those
    /// steps to fail, to see the checklist without changing a device. Delete the default to go back.
    static var testOverride: String? { UserDefaults.standard.string(forKey: "DMFastTouchSetupTest") }

    func facts(for device: DeviceController) -> FastTouchFacts {
        let c = checked[device.id]
        let f = FastTouchFacts(family: device.family,
                               paired: c.map { $0.facts?.paired ?? false },
                               developerMode: c?.facts?.developerMode ?? .unknown,
                               osVersion: c?.facts?.osVersion ?? device.info?.systemVersion,
                               ready: device.fastTouchReady, status: device.fastTouchStatus)
        return f.forcing(Self.testOverride)
    }

    func setup(for device: DeviceController) -> FastTouchSetup { FastTouchSetup(facts(for: device)) }

    /// Asks devicectl again (about 0.5 s). Once pairing, Developer Mode and the OS are fine but fast touch never
    /// started (devicectl could not see the device earlier), starts it.
    func refresh(_ device: DeviceController) async {
        guard device.family.isApple else { return }
        if let running = inFlight[device.id] { await running.value; return }
        let task = Task { @MainActor in
            guard let all = await DeviceDirectory.developerFacts() else { return }
            let model = device.info?.model ?? ""
            // The device fast touch is bound to, else the one CoreDeviceMatch singles out (never the first of a model).
            let candidates = all.map { CoreDeviceMatch.Candidate(udid: $0.udid, model: $0.model, name: $0.name) }
            let udid = device.hardwareUDID ?? CoreDeviceMatch.udid(model: model, name: device.reportedName, in: candidates)
            let match = all.first { $0.udid == udid }
            checked[device.id] = Checked(facts: match, at: Date())
            let s = setup(for: device)
            if !s.isReady, s.steps.prefix(3).allSatisfy({ $0.state == .done }), device.hid == nil, device.isConnected {
                device.startFastTouch()
            }
        }
        inFlight[device.id] = task
        await task.value
        inFlight[device.id] = nil
    }

    /// The agent tools' error while fast touch isn't ready: checks devicectl first when the facts are old.
    func agentMessage(for device: DeviceController) async -> String {
        if Date().timeIntervalSince(checked[device.id]?.at ?? .distantPast) > 10 { await refresh(device) }
        return setup(for: device).agentMessage
    }
}

/// The compact banner at the top of a mirror window while fast touch isn't ready (iPhone and iPad).
struct FastTouchBanner: View {
    let device: DeviceController
    @State private var store = FastTouchSetupStore.shared
    @State private var showSetup = false
    @State private var since = Date()
    @State private var now = Date()

    private var setup: FastTouchSetup { store.setup(for: device) }
    /// A step that is known to be missing shows at once; plain connecting only after a while.
    private var visible: Bool {
        if showSetup { return true }
        guard device.family.isApple, device.isConnected, !setup.isReady, !store.hiddenBanners.contains(device.id) else { return false }
        return setup.missing.contains { $0.kind != .ready } || now.timeIntervalSince(since) > 20
    }

    var body: some View {
        GeometryReader { geo in
            // Below the iPhone's Dynamic Island or notch (beside it in landscape), which is drawn over the screen.
            let clear = DeviceFrame.cutoutClearance(model: device.info?.model ?? "", interface: device.shownInterface)
            VStack {
                if visible { banner.transition(.move(edge: .top).combined(with: .opacity)) }
                Spacer()
            }
            .padding(EdgeInsets(top: clear.top * geo.size.height, leading: clear.leading * geo.size.width,
                                bottom: clear.bottom * geo.size.height, trailing: clear.trailing * geo.size.width))
        }
        .animation(.easeInOut(duration: 0.25), value: visible)
        .task(id: device.isConnected) {
            since = Date()
            var wasForced = FastTouchSetupStore.testOverride?.isEmpty == false
            while !Task.isCancelled, device.family.isApple {
                now = Date()
                // The test switch isn't observed, so check again once when it changes, too.
                let forcedNow = FastTouchSetupStore.testOverride?.isEmpty == false
                if !device.fastTouchReady || forcedNow != wasForced { await store.refresh(device) }
                wasForced = forcedNow
                try? await Task.sleep(for: .seconds(device.fastTouchReady ? 10 : 5))
            }
        }
    }

    private var banner: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "hand.tap")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(setup.bannerText)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Set Up Fast Touch") { showSetup.toggle() }
                .controlSize(.small)
                .lineLimit(1)
                .fixedSize()
                .accessibilityHint("Shows the steps to control this \(device.family.name) from the Mac")
                .popover(isPresented: $showSetup, arrowEdge: .bottom) { FastTouchSetupPanel(device: device) }
            Button { store.hiddenBanners.insert(device.id) } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Hide")
                .accessibilityLabel("Hide fast touch banner")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Fast touch isn't ready")
    }
}

/// The Set Up Fast Touch checklist: each step ticked when it is done, its fix when not. Checks again every few
/// seconds while open, and says so when fast touch becomes ready.
struct FastTouchSetupPanel: View {
    let device: DeviceController
    @Environment(\.dismiss) private var dismiss
    @State private var store = FastTouchSetupStore.shared
    @State private var checking = false
    @State private var tapResult: String?
    @State private var becameReady = false

    private var setup: FastTouchSetup { store.setup(for: device) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: setup.isReady ? "checkmark.circle.fill" : device.family.symbol)
                    .font(.title2)
                    .foregroundStyle(setup.isReady ? Color.green : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(setup.isReady ? "Fast Touch Is Ready" : "Set Up Fast Touch").font(.headline)
                    Text(setup.isReady ? "Click, drag and type on \(device.name) from this Mac."
                         : "Control \(device.name) from this Mac. One time only.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if checking { ProgressView().controlSize(.small).accessibilityLabel("Checking") }
            }
            Divider()
            ForEach(Array(setup.steps.enumerated()), id: \.element.id) { index, step in
                stepRow(index + 1, step)
            }
            Divider()
            HStack {
                Link("Full steps in the README", destination: FastTouchSetup.readmeURL)
                    .font(.caption)
                Spacer()
                if setup.isReady {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(16)
        .frame(width: 360)
        .task(id: device.isConnected) {
            var wasForced = Self.forced
            while !Task.isCancelled {
                // The test switch isn't observed, so check again once when it changes, too.
                let forcedNow = Self.forced
                if !device.fastTouchReady || forcedNow || forcedNow != wasForced {
                    checking = true
                    await store.refresh(device)
                    checking = false
                }
                wasForced = forcedNow
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onChange(of: setup.isReady) { was, now in
            guard now, !was else { return }
            becameReady = true
            Task {
                try? await Task.sleep(for: .seconds(4))
                if becameReady, tapResult == nil { dismiss() }
            }
        }
    }

    private static var forced: Bool { FastTouchSetupStore.testOverride?.isEmpty == false }

    @ViewBuilder private func stepRow(_ number: Int, _ step: FastTouchSetup.Step) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Group {
                switch step.state {
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .missing: Image(systemName: "\(number).circle.fill").foregroundStyle(.orange)
                case .unknown: Image(systemName: "\(number).circle").foregroundStyle(.secondary)
                }
            }
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(step.title).fontWeight(step.state == .missing ? .semibold : .regular)
                if step.state != .done, step.kind != .ready || step.state == .missing {
                    Text(step.fix)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if step.kind == .ready { readyActions(step) }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(number), \(step.title), \(step.state == .done ? "done" : step.state == .missing ? "to do" : "not checked yet")")
        .accessibilityHint(step.state == .done ? "" : step.fix)
    }

    @ViewBuilder private func readyActions(_ step: FastTouchSetup.Step) -> some View {
        HStack(spacing: 8) {
            if step.state == .done {
                Button("Test Tap") { testTap() }
                    .controlSize(.small)
                    .help("Taps the middle of the status bar on the \(device.family.name)")
            } else {
                Button("Retry") {
                    device.startFastTouch(force: true)
                    Task { await store.refresh(device) }
                }
                .controlSize(.small)
                .help("Starts fast touch again")
            }
            if let tapResult { Text(tapResult).font(.caption).foregroundStyle(.secondary) }
        }
        .lineLimit(1)
        .padding(.top, 2)
    }

    /// One tap in the middle of the status bar (harmless: at most scrolls a list to the top), timed.
    private func testTap() {
        becameReady = false
        tapResult = "Tapping"
        let control = device.deviceControl
        Task {
            let start = Date()
            do {
                let size = await control.screenSize()
                try await control.tap(x: size.width / 2, y: 6)
                tapResult = "Tapped in \(Int(Date().timeIntervalSince(start) * 1000)) ms"
            } catch {
                tapResult = FriendlyError.text(for: error, device: device.family.name, context: "test tap")
            }
        }
    }
}

/// Settings, Control: the Set Up Fast Touch button for a device that isn't ready.
struct FastTouchSetupButton: View {
    let device: DeviceController
    @State private var show = false

    var body: some View {
        // Stays while its checklist is open, so the checklist can show the ready state.
        if device.family.isApple, !device.fastTouchReady || show { button }
    }

    private var button: some View {
        Button("Set Up Fast Touch") { show.toggle() }
            .controlSize(.small)
            .lineLimit(1)
            .fixedSize()
            .accessibilityHint("Shows the steps to control \(device.name) from this Mac")
            .popover(isPresented: $show, arrowEdge: .bottom) { FastTouchSetupPanel(device: device) }
    }
}
