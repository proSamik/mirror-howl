import AppKit
import SwiftUI
import MirrorHowlKit

@main
struct MirrorHowlMacApp: App {
    @State private var model: MacModel

    init() {
        // Started as the text recognition helper (a fresh Vision reader, see TextReader): read one picture and exit.
        TextReader.runAsHelperIfAsked()
        TextReader.helperExecutable = Bundle.main.executableURL
        // Builds before 0.4.0 had another bundle id: bring their settings over before anything reads them.
        LegacyMigration.copyOldDefaults()
        TextReader.shared.simulateBrokenReader = UserDefaults.standard.bool(forKey: "DMSimulateBrokenTextReader")
        let model = MacModel()
        _model = State(initialValue: model)
        // Start at launch, not when the first window appears: devices and agents (MCP) can connect even when the app
        // opens with no window (login item, `open -g`, all windows closed last time). start() runs only once.
        Task { @MainActor in model.start() }
    }

    var body: some Scene {
        // One window per device (its id is the window's value), opened from the device list, the menu bar or the
        // Device menu. A window with no device (at launch, ⌘N) is the device list.
        WindowGroup("Mirror Howl", id: MainWindow.listWindowID, for: String.self) { $deviceId in
            MainWindow(deviceId: $deviceId)
                .environment(model)
                .task { model.start() }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 820, height: 600)
        .commands {
            DeviceCommands(model: model)
            WindowSizeCommands()
        }

        WindowGroup("Camera", id: CameraPanel.windowID, for: String.self) { $deviceId in
            CameraPanel(deviceId: deviceId)
                .environment(model)
        }
        .windowResizability(.contentSize)

        WindowGroup("Received Files", id: ReceivedFilesPanel.windowID, for: String.self) { $deviceId in
            ReceivedFilesPanel(deviceId: deviceId)
                .environment(model)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 340, height: 480)

        Window("Pair New Device", id: PairingView.windowID) {
            PairingView(isWindow: true)
                .environment(model)
                .frame(width: 540)
        }
        .windowResizability(.contentSize)

        MenuBarExtra {
            MirrorHowlMenu().environment(model)
        } label: {
            MenuBarLabel().environment(model)
        }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

// MARK: Focus

/// The device of the key window: menu commands and shortcuts act on it.
struct FocusedDeviceKey: FocusedValueKey { typealias Value = DeviceController }

extension FocusedValues {
    var focusedDevice: DeviceController? {
        get { self[FocusedDeviceKey.self] }
        set { self[FocusedDeviceKey.self] = newValue }
    }
}

// MARK: Menu bar

struct WindowSizeCommands: Commands {
    @FocusedValue(\.focusedDevice) private var d

    var body: some Commands {
        CommandGroup(before: .windowArrangement) {
            Button("Actual Size") { d?.zoom = 1 }.keyboardShortcut("0", modifiers: [.command]).disabled(d == nil)
            Button("\(d?.family.name ?? "Device") Size") { d.map { $0.zoom = $0.family == .iphone ? 1 : 0.75 } }
                .keyboardShortcut("9", modifiers: [.command]).disabled(d == nil)
            Button("Zoom In") { d.map { $0.zoom = min(3, $0.zoom * 1.15) } }.keyboardShortcut("=", modifiers: [.command]).disabled(d == nil)
            Button("Zoom Out") { d.map { $0.zoom = max(0.3, $0.zoom / 1.15) } }.keyboardShortcut("-", modifiers: [.command]).disabled(d == nil)
            Divider()
        }
    }
}

struct DeviceCommands: Commands {
    let model: MacModel
    @FocusedValue(\.focusedDevice) private var d

    var body: some Commands {
        CommandMenu("Device") {
            Button("Home Screen") { d?.system(.home) }.deviceShortcut(.home)
            Button("Back") { d?.system(.back) }.deviceShortcut(.back)
            Button("App Switcher") { d?.system(.appSwitcher) }.deviceShortcut(.appSwitcher)
            Button("Spotlight") { d?.system(.spotlight) }.deviceShortcut(.spotlight)
            Button("Control Center") { d?.system(.controlCenter) }.deviceShortcut(.controlCenter)
            Button("Notification Center") { d?.system(.notificationCenter) }.deviceShortcut(.notificationCenter)
            Button("Lock \(d?.family.name ?? "Device")") { d?.system(.lock) }.deviceShortcut(.lock)
            Button("Rotate") { d?.rotate(to: nil) }.deviceShortcut(.rotate)
            Menu("Rotate To") { if let d { RotateMenuItems(device: d) } }
            Divider()
            Button("Volume Up") { d?.perform("Volume Up") { try await $0.press(.volumeUp) } }.keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button("Volume Down") { d?.perform("Volume Down") { try await $0.press(.volumeDown) } }.keyboardShortcut(.downArrow, modifiers: [.command, .option])
            SoundMenuItems(device: d)
            Divider()
            Button("Start Sharing") { model.run(on: d) { try await d?.startScreenShare() } }
            Button("Stop Sharing") { model.run(on: d) { try await d?.stopScreenShare() } }
            Menu("Camera") {
                Button("Front Camera") { model.run(on: d) { try await d?.setCamera(on: true, position: .front) } }
                Button("Back Camera") { model.run(on: d) { try await d?.setCamera(on: true, position: .back) } }
                Button("Camera Off") { model.run(on: d) { try await d?.setCamera(on: false, position: nil) } }
            }
            Button("Save Screenshot") { d?.takeScreenshot() }.deviceShortcut(.screenshot)
            Button(d?.recording.isRecording == true ? "Stop Recording" : "Start Recording") { d?.recording.toggle() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(d == nil || (d?.hasScreen != true && d?.recording.isRecording != true))
            Menu("Record") { if let d { RecordMenuItems(device: d) } }.disabled(d == nil)
            Button("Switch Screen and Camera") { d?.toggleScreenCamera() }.deviceShortcut(.screenCamera)
            OpenCameraPanelButton(device: d)
            OpenReceivedFilesButton(device: d)
            #if DEBUG
            Button("Debug Overlay") { model.showDebugOverlay.toggle() }.keyboardShortcut("d", modifiers: [.command, .option])
            #endif
            Divider()
            Button("Send Mac Clipboard to \(d?.family.name ?? "Device")") { d?.sendMacClipboard() }.keyboardShortcut("v", modifiers: [.command, .shift])
            Button("Copy \(d?.family.name ?? "Device") Clipboard") { d?.copyIPadClipboard() }.keyboardShortcut("c", modifiers: [.command, .shift])
            Menu("Send Keyboard Shortcut (best effort)") {
                Button("Command-H (Home)") { d?.perform("Command-H") { try await $0.pressShortcut(key: "h", modifiers: [.command]) } }
                Button("Command-Space (Spotlight)") { d?.perform("Command-Space") { try await $0.pressShortcut(key: " ", modifiers: [.command]) } }
                Button("Command-Tab (App Switcher)") { d?.perform("Command-Tab") { try await $0.pressShortcut(key: "\t", modifiers: [.command]) } }
            }
            Divider()
            Menu("Show Device") {
                ForEach(model.connectedDevices) { device in
                    OpenDeviceWindowButton(model: model, device: device)
                }
                if model.connectedDevices.isEmpty { Text("No device connected") }
            }
            OpenPairingButton().keyboardShortcut("p", modifiers: [.command, .shift])
            Button("Lock Mirror Howl") { model.appLock.lockNow() }
                .keyboardShortcut("l", modifiers: [.command, .shift])
                .disabled(!model.appLock.requireUnlock)
        }
    }
}

extension View {
    /// The Control-Command shortcut of a device action (one table: menus, tooltips and the README agree).
    func deviceShortcut(_ s: DeviceShortcut) -> some View {
        keyboardShortcut(KeyEquivalent(s.key), modifiers: [.control, .command])
    }
}

/// Opens (or brings forward) the window of a device.
struct OpenDeviceWindowButton: View {
    /// Passed in: menu commands do not get the environment.
    let model: MacModel
    @Environment(\.openWindow) private var openWindow
    let device: DeviceController

    var body: some View {
        Button(device.name, systemImage: device.family.symbol) { model.showWindow(of: device.id) { openWindow(value: $0) } }
    }
}

struct OpenPairingButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Pair New Device") { openWindow(id: PairingView.windowID) }
    }
}

extension MacModel {
    /// Runs an action and shows its result (or error) as a short toast on that device's windows.
    func run(on device: DeviceController? = nil, _ action: @escaping @MainActor () async throws -> String?) {
        Task { @MainActor in
            do {
                if let text = try await action() { showToast(text, on: device) }
            } catch {
                showToast(FriendlyError.text(for: error, device: device?.family.name ?? "device"), on: device)
            }
        }
    }

    func showToast(_ text: String, on device: DeviceController? = nil) {
        if let d = device ?? selectedDevice { d.showToast(text) } else { toast = text }
    }
}

// MARK: Main window

/// The window is the device: a rounded screen in a thin dark bezel with a soft shadow, nothing else.
/// On hover a slim strip with the window buttons and a few icons appears above it.
struct MainWindow: View {
    @Environment(MacModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.appearsActive) private var appearsActive
    @Binding var deviceId: String?
    @State private var hovering = false

    static let stripHeight: CGFloat = 28
    /// The window group's id: a window of it with no device is the device list.
    static let listWindowID = "main"
    /// The one opaque colour of the strip, the bezel and the window itself.
    static let surface = Color(white: 0.06)
    /// The title strip: solid medium-dark grey, distinct from the black bezel (like iPhone Mirroring).
    static let stripSurface = Color(white: 0.19)
    static let surfaceNS = NSColor(white: 0.06, alpha: 1)
    /// The iPad bezel: near-black with light falling from the top left, so it reads as a device.
    static let rimGradient = LinearGradient(colors: [Color(white: 0.11), Color(white: 0.04), Color(white: 0.07)],
                                            startPoint: .topLeading, endPoint: .bottomTrailing)

    /// The window's outer edge: a hairline, or for the thick iPad rim a bevel lit from the top left.
    static func edge(thick: Bool) -> AnyShapeStyle {
        thick ? AnyShapeStyle(LinearGradient(colors: [Color(white: 0.45), Color(white: 0.16), Color(white: 0.30)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
              : AnyShapeStyle(Color.white.opacity(0.12))
    }
    /// The rim around the screen: a slim black bezel lit from the top left, so the window reads as the device.
    /// iPad: 14 pt (no notch; the camera sits in the bezel). iPhone: 8 pt, like its thinner real bezel. No device
    /// (pairing, choosing): a hairline.
    static func bezel(for family: DeviceFamily?) -> CGFloat {
        switch family {
        case .ipad: return 14
        case .iphone, .android: return 8
        case nil: return 3
        }
    }

    var body: some View {
        let device = deviceId.flatMap { model.device($0) }
        let bezel = Self.bezel(for: device?.isConnected == true ? device?.family : nil)
        GeometryReader { geo in
            let inner = innerRadius(device, windowWidth: geo.size.width, bezel: bezel)
            VStack(spacing: 0) {
                // The toolbar: grey and opaque while shown; outside the window's shape (clear) while hidden.
                ZStack {
                    Self.stripSurface.overlay(WindowDragArea())
                    TitleStrip(device: device, width: geo.size.width)
                }
                .frame(height: Self.stripHeight)
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
                DeviceBezel(device: device, bezel: bezel, innerRadius: inner)
            }
            // One continuous shape: the device's rounded rect, reaching up over the toolbar while it shows.
            // No seams, nothing behind it shows through; outside it the window is clear.
            .clipShape(ChromeShape(chromeShown: hovering, stripHeight: Self.stripHeight, cornerRadius: inner + bezel))
            .overlay(ChromeShape(chromeShown: hovering, stripHeight: Self.stripHeight, cornerRadius: inner + bezel)
                .stroke(Self.edge(thick: bezel > 3), lineWidth: bezel > 3 ? 1.5 : 0.5).allowsHitTesting(false))
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.2), value: hovering)
        .background(HoverTracker(hovering: $hovering))
        .background(WindowChrome(deviceSize: windowDeviceSize(device), zoom: device?.zoom ?? 1, showButtons: hovering,
                                 stripHeight: Self.stripHeight, bezel: bezel, autosaveName: deviceId.map { "MirrorHowl.\($0)" },
                                 onUserZoom: { z in device?.zoom = z }))
        .frame(minWidth: 300, minHeight: 240)
        .navigationTitle(device?.name ?? "Mirror Howl") // hidden, but used by Mission Control and the Window menu
        .focusedSceneValue(\.focusedDevice, device)
        .task { if model.appLock.isLocked { await model.appLock.unlock() } }
        .background(WindowReporter { window in
            guard let deviceId else { model.listWindow = window; return nil }
            model.windowAppeared(window, deviceId: deviceId)
            return { model.windowClosed(deviceId: deviceId, window: window) }
        })
        .onChange(of: appearsActive) { _, active in if active, let deviceId { model.selectedDeviceId = deviceId } }
    }

    /// The screen corner radius in window points: the device's real radius (it sends it) times the window scale,
    /// else the model estimate.
    private func innerRadius(_ device: DeviceController?, windowWidth: CGFloat, bezel: CGFloat) -> CGFloat {
        let points = windowDeviceSize(device)
        let screenWidth = max(1, windowWidth - 2 * bezel)
        let scale = points.width > 0 ? screenWidth / points.width : 1
        let family = device?.family ?? .ipad
        let real = device?.info?.cornerRadii?.first ?? device?.info?.displayCornerRadius
            ?? Double(DeviceFrame.cornerRadius(shortSide: min(points.width, points.height), family: family))
        return CGFloat(real) * scale
    }

    /// Device size in points for the window: the device, else a pleasant size for pairing and choosing.
    private func windowDeviceSize(_ device: DeviceController?) -> CGSize {
        guard let device, device.isConnected else { return CGSize(width: 720, height: 520) }
        return device.displayPointSize
    }
}

/// The device: bezel, camera dot, and the screen content for the current state.
struct DeviceBezel: View {
    @Environment(MacModel.self) private var model
    let device: DeviceController?
    let bezel: CGFloat
    let innerRadius: CGFloat

    var body: some View {
        GeometryReader { geo in
            let b = bezel
            let screen = CGRect(x: b, y: b, width: max(0, geo.size.width - 2 * b), height: max(0, geo.size.height - 2 * b))
            let inner = innerRadius
            ZStack(alignment: .topLeading) {
                // The rim: near-black, inside the window's one shape. Dragging it moves the window.
                Rectangle()
                    .fill(b > 3 ? AnyShapeStyle(MainWindow.rimGradient) : AnyShapeStyle(MainWindow.surface))
                    .background(WindowDragArea())
                ScreenContent(device: device)
                    .frame(width: screen.width, height: screen.height)
                    .clipShape(RoundedRectangle(cornerRadius: inner, style: .continuous))
                    .offset(x: b, y: b)
                if let device, let dot = cameraDot(device) {
                    // Centred on the screen's edge (half over the rim, half over the picture), above the video, sized
                    // with the window's scale like the real camera: about 7 pt at 1:1.
                    let scale = device.displayPointSize.width > 0 ? screen.width / device.displayPointSize.width : 1
                    CameraDot(streaming: device.hasCamera, alongX: dot.alongX, size: max(5, 7 * scale))
                        .position(x: screen.minX + dot.point.x * screen.width + dot.push.width,
                                  y: screen.minY + dot.point.y * screen.height + dot.push.height)
                        .zIndex(10)
                }
                if let device, let info = device.info, info.family == .android, device.hasScreenPicture {
                    // Android: the notch or punch hole the phone reports, turned with the picture.
                    ForEach(Array((info.cutout?.rects(turned: info.orientation) ?? []).enumerated()), id: \.offset) { _, c in
                        let r = CGRect(x: screen.minX + c.x * screen.width, y: screen.minY + c.y * screen.height,
                                       width: c.w * screen.width, height: c.h * screen.height)
                        UnevenRoundedRectangle(topLeadingRadius: 2, bottomLeadingRadius: min(r.width, r.height) / 2,
                                               bottomTrailingRadius: min(r.width, r.height) / 2, topTrailingRadius: 2, style: .continuous)
                            .fill(.black)
                            .frame(width: r.width, height: r.height)
                            .position(x: r.midX, y: r.midY)
                            .allowsHitTesting(false)
                            .zIndex(10)
                    }
                }
                if let device, let model = device.info?.model, let cut = DeviceFrame.cutoutRect(model: model, interface: interface(device)) {
                    // iPhone: Dynamic Island or notch drawn over the screen, with the camera-on dot beside it.
                    let r = CGRect(x: screen.minX + cut.minX * screen.width, y: screen.minY + cut.minY * screen.height,
                                   width: cut.width * screen.width, height: cut.height * screen.height)
                    RoundedRectangle(cornerRadius: min(r.width, r.height) / 2, style: .continuous)
                        .fill(.black)
                        .frame(width: r.width, height: r.height)
                        .position(x: r.midX, y: r.midY)
                        .allowsHitTesting(false)
                        .zIndex(10)
                    if device.hasCamera {
                        Circle().fill(.green).frame(width: 4, height: 4)
                            .position(r.width > r.height ? CGPoint(x: r.maxX + 6, y: r.midY) : CGPoint(x: r.midX, y: r.maxY + 6))
                            .allowsHitTesting(false)
                    }
                }
            }
        }
    }

    /// Camera dot position (normalized in the screen) and how far to push it out into the bezel.
    /// The real interface orientation (SpringBoard), else a guess from the screen's shape.
    private func interface(_ device: DeviceController) -> MirrorHowlKit.InterfaceOrientation {
        if let o = device.interfaceOrientation { return o }
        let s = device.hasScreenPicture ? device.screenSize : device.displayPointSize
        return s.width > s.height ? .landscapeRight : .portrait
    }

    private func cameraDot(_ device: DeviceController) -> (point: CGPoint, push: CGSize, alongX: Bool)? {
        guard let model = device.info?.model, let p = DeviceFrame.cameraDot(model: model, interface: interface(device)) else { return nil }
        // A thick rim holds the whole lens (centred in it); a hairline rim leaves it half over the picture.
        let half = bezel > 3 ? bezel / 2 : 0
        let push = CGSize(width: p.x <= 0 ? -half : (p.x >= 1 ? half : 0), height: p.y <= 0 ? -half : (p.y >= 1 ? half : 0))
        return (p, push, p.y <= 0 || p.y >= 1)
    }
}

/// The iPad's front camera in the bezel, with a green dot while the camera streams (like the privacy indicator).
struct CameraDot: View {
    let streaming: Bool
    let alongX: Bool
    var size: CGFloat = 7

    var body: some View {
        let layout = alongX ? AnyLayout(HStackLayout(spacing: size * 0.5)) : AnyLayout(VStackLayout(spacing: size * 0.5))
        layout {
            // Black lens with a dark grey ring: visible over both the rim and the picture.
            Circle().fill(.black)
                .overlay(Circle().strokeBorder(Color(white: 0.28), lineWidth: max(1, size * 0.18)))
                .overlay(Circle().fill(Color(red: 0.2, green: 0.25, blue: 0.45).opacity(0.8)).padding(size * 0.32))
                .frame(width: size, height: size)
            if streaming { Circle().fill(.green).frame(width: size * 0.55, height: size * 0.55) }
        }
        .allowsHitTesting(false)
    }
}

/// What fills the screen area.
struct ScreenContent: View {
    @Environment(MacModel.self) private var model
    let device: DeviceController?

    var body: some View {
        ZStack {
            if model.appLock.isLocked {
                BlurredBackdrop(image: device?.posterImage)
                MacLockedView().environment(\.colorScheme, .dark)
            } else if device == nil {
                StartScreen { DeviceListView() }
            } else if let device, device.isConnected {
                if device.hasScreen && device.mainView == .camera && device.hasCamera {
                    // Camera chosen in the strip: the camera fills the device frame.
                    CameraView(device: device, mirrored: device.mirrorPreview && device.cameraPosition == .front, fill: true)
                        .overlay(CameraToolsOverlay(device: device, fill: true, mirrored: device.mirrorPreview && device.cameraPosition == .front))
                        .overlay(CameraOverlay(device: device, fill: true))
                } else if device.hasScreen {
                    MirrorView(device: device, onDropFiles: { urls in sendFiles(urls, to: device) })
                        .id(device.id)
                    if let image = device.stillImage {
                        // The stream paused (system UI): show a CoreDevice screenshot until it is live again.
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).allowsHitTesting(false)
                    }
                    if device.hasCamera { CameraPiP(device: device) }
                    if device.isReconnecting, !device.screenPaused, !device.isLocked {
                        // Never blank: the last frame stays, dimmed, until the picture is back.
                        Color.black.opacity(0.35).allowsHitTesting(false)
                        Label { Text("Reconnecting") } icon: { ProgressView().controlSize(.small) }
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                            .allowsHitTesting(false)
                    }
                    if device.screenPaused || device.isLocked {
                        // ReplayKit pauses on lock: no frozen picture, say what to do.
                        BlurredBackdrop(image: device.posterImage)
                        LockMessage(title: "\(device.family.name) Is Locked", subtitle: "Unlock it to continue.", badge: device.family.symbol)
                            .environment(\.colorScheme, .dark)
                    }
                } else if device.hasCamera {
                    // Camera only: the window keeps the device's shape; the picture fills it.
                    CameraView(device: device, mirrored: device.mirrorPreview && device.cameraPosition == .front, fill: true)
                        .overlay(CameraToolsOverlay(device: device, fill: true, mirrored: device.mirrorPreview && device.cameraPosition == .front))
                        .overlay(CameraOverlay(device: device, fill: true))
                } else if device.isLocked {
                    BlurredBackdrop(image: device.posterImage)
                    LockMessage(title: "\(device.family.name) Is Locked", subtitle: "Unlock your \(device.family.name) with Face ID or its passcode to continue.", badge: device.family.symbol)
                        .environment(\.colorScheme, .dark)
                } else {
                    StartScreen { IdleDeviceView(device: device) }
                }
            } else {
                StartScreen {
                    let family = device.flatMap { model.family(of: $0.id) }?.name ?? "iPhone or iPad"
                    StateMessage(symbol: device.flatMap { model.family(of: $0.id) }?.symbol ?? "ipad.and.iphone",
                                 title: device?.name ?? "Open Mirror Howl",
                                 subtitle: "\(family) Device",
                                 detail: Text("Open \(AppName.inline()) on your \(family). Paired devices connect by themselves when the app is open and both are on the same Wi-Fi."))
                }
            }
            if let device, device.family.isApple, !model.appLock.isLocked { FastTouchBanner(device: device) }
            if let device, !model.appLock.isLocked { SoundHint(device: device) }
            VStack {
                Spacer()
                if let toast = device?.toast ?? model.toast {
                    HStack(spacing: 10) {
                        Text(toast).font(.callout)
                        if let device, let action = device.toastAction {
                            Button(action.title) { device.runToastAction(action) }
                                .buttonStyle(.borderless)
                                .font(.callout.bold())
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 14)
                    .transition(.opacity)
                    .allowsHitTesting(device?.toastAction != nil)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: device?.toast)
            if let device { ScreenshotFlash(count: device.flashCount) }
            #if DEBUG
            if let device, model.showDebugOverlay { DebugOverlay(device: device) }
            #endif
        }
    }

    private func sendFiles(_ urls: [URL], to device: DeviceController) {
        Task { @MainActor in
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                device.showToast("Sending \(url.lastPathComponent)", seconds: 120)
                do { device.showToast(try await device.sendFile(at: url)) } catch { device.showToast(FriendlyError.text(for: error, device: device.family.name, context: "send file")) }
            }
        }
    }
}

/// Blurred last frame, else a deep blue and purple gradient.
struct BlurredBackdrop: View {
    let image: NSImage?

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.08, green: 0.1, blue: 0.3), Color(red: 0.25, green: 0.1, blue: 0.35), Color(red: 0.05, green: 0.05, blue: 0.12)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill).blur(radius: 28).opacity(0.85)
            }
            Color.black.opacity(0.35)
        }
        .allowsHitTesting(false)
    }
}

/// A big translucent lock with a small badge, a bold title and one line under it.
struct LockMessage: View {
    let title: String
    let subtitle: String
    let badge: String

    var body: some View {
        VStack(spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 64, weight: .regular))
                    .foregroundStyle(.white.opacity(0.75))
                Image(systemName: badge)
                    .font(.system(size: 18, weight: .semibold))
                    .padding(6)
                    .background(.ultraThinMaterial, in: Circle())
                    .offset(x: 14, y: 8)
            }
            .padding(.bottom, 6)
            Text(title).font(.title2.bold())
            Text(subtitle).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
        }
        .padding()
    }
}

struct MacLockedView: View {
    @Environment(MacModel.self) private var model

    var body: some View {
        VStack(spacing: 18) {
            LockMessage(title: "Mirror Howl Is Locked", subtitle: "Touch ID or enter the Mac login to continue.", badge: "touchid")
            Button {
                Task { await model.appLock.unlock() }
            } label: {
                Text("Use Password…").padding(.horizontal, 10)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .disabled(model.appLock.isAuthenticating)
            if let message = model.appLock.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Slim strip above the device, shown on hover: room for the window buttons, then icons on the right.
struct TitleStrip: View {
    @Environment(MacModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    let device: DeviceController?
    /// The window's width: buttons that don't fit move into "…" (priority: Home, App Switcher, Spotlight,
    /// Screen/Camera, Screenshot, Rotate).
    var width: CGFloat = 1000

    var body: some View {
        let layout = StripLayout.visible(windowWidth: Double(width), android: device?.family == .android,
                                         recording: device?.recording.isRecording == true)
        HStack(spacing: StripLayout.spacing) {
            Spacer(minLength: 0)
            if let d = device, d.isConnected, !model.appLock.isLocked {
                ForEach(layout.shown, id: \.self) { item in stripButton(item, d) }
            }
            Menu {
                if let d = device, d.isConnected, !layout.overflow.isEmpty {
                    // What did not fit in the strip comes first.
                    ForEach(layout.overflow, id: \.self) { item in overflowItem(item, d) }
                    Divider()
                }
                if let d = device, d.isConnected {
                    Button("Control Center") { d.system(.controlCenter) }
                    Button("Notification Center") { d.system(.notificationCenter) }
                    Button("Lock \(d.family.name)") { d.system(.lock) }
                    Divider()
                    Button("Volume Up") { d.perform("Volume Up") { try await $0.press(.volumeUp) } }
                    Button("Volume Down") { d.perform("Volume Down") { try await $0.press(.volumeDown) } }
                    if !layout.shown.contains(.sound) { SoundMenuItems(device: d) }
                    Divider()
                    OpenCameraPanelButton(device: d)
                    Menu("Camera") {
                        Button("Front") { model.run { try await d.setCamera(on: true, position: .front) } }
                        Button("Back") { model.run { try await d.setCamera(on: true, position: .back) } }
                        Button("Off") { model.run { try await d.setCamera(on: false, position: nil) } }
                    }
                    OpenReceivedFilesButton(device: d)
                    if d.hasScreen {
                        Button("Stop Sharing") { model.run { try await d.stopScreenShare() } }
                        Button("Save Screenshot") { d.takeScreenshot() }
                    } else {
                        Button("Start Sharing") { model.run { try await d.startScreenShare() } }
                    }
                    Divider()
                }
                Button("Settings…") { openSettings() }
            } label: {
                Image(systemName: "ellipsis.circle").foregroundStyle(Color.white.opacity(0.9))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")
        }
        .padding(.horizontal, StripLayout.padding)
        .foregroundStyle(Color.white.opacity(0.85))
        .tint(.white)

    }

    @ViewBuilder private func stripButton(_ item: StripLayout.Item, _ d: DeviceController) -> some View {
        switch item {
        case .home: icon("house.fill", DeviceShortcut.home.help) { d.system(.home) }
        case .back: icon("chevron.backward", DeviceShortcut.back.help) { d.system(.back) }
        case .appSwitcher: icon("rectangle.stack", DeviceShortcut.appSwitcher.help) { d.system(.appSwitcher) }
        case .spotlight: icon("magnifyingglass", DeviceShortcut.spotlight.help) { d.system(.spotlight) }
        case .rotate:
            icon("rotate.right", DeviceShortcut.rotate.help + ". Right-click for a side.") { d.rotate(to: nil) }
                .contextMenu { RotateMenuItems(device: d) }
        case .screenshot:
            icon("camera.viewfinder", DeviceShortcut.screenshot.help) { d.takeScreenshot() }.disabled(!d.hasScreen)
        case .record: RecordStripButton(device: d)
        case .sound: SoundStripButton(device: d)
        case .screenCamera: ScreenCameraSwitch(device: d)
        }
    }

    @ViewBuilder private func overflowItem(_ item: StripLayout.Item, _ d: DeviceController) -> some View {
        switch item {
        case .home: Button("Home Screen") { d.system(.home) }
        case .back: Button("Back") { d.system(.back) }
        case .appSwitcher: Button("App Switcher") { d.system(.appSwitcher) }
        case .spotlight: Button("Spotlight") { d.system(.spotlight) }
        case .rotate: Menu("Rotate") { Button("Rotate") { d.rotate(to: nil) }; RotateMenuItems(device: d) }
        case .screenshot: Button("Screenshot") { d.takeScreenshot() }.disabled(!d.hasScreen)
        case .record: Menu("Record") { RecordMenuItems(device: d) }
        case .sound: EmptyView() // in the menu's sound items below
        case .screenCamera:
            Button("Show Screen") { d.mainView = .screen }
            Button("Show Camera") { d.showCamera() }
        }
    }

    private func icon(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.9))
                .frame(width: 28, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// Paired and connected, nothing streaming.
struct IdleDeviceView: View {
    @Environment(MacModel.self) private var model
    let device: DeviceController

    var body: some View {
        VStack(spacing: 16) {
            DeviceTitle(symbol: device.family.symbol, name: device.name, subtitle: "\(device.family.name) Device")
            if let message = device.shareMessage, !device.isStartingShare {
                Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
            }
            HStack(spacing: 12) {
                ShareButton(device: device, prominent: true)
                Menu {
                    Button("Front Camera") { model.run { try await device.setCamera(on: true, position: .front) } }
                    Button("Back Camera") { model.run { try await device.setCamera(on: true, position: .back) } }
                } label: {
                    Label("Camera", systemImage: "video")
                }
                .menuStyle(.button)
                .buttonStyle(.bordered)
                .fixedSize()
            }
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            if !device.family.isApple, !device.fastTouchReady {
                Text("\(DeviceController.androidControlOff) Then the Mac can tap Start for you.")
                    .font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
            } else if !device.fastTouchReady {
                Text("Start Sharing needs fast touch (Settings, Control). Or tap Start Sharing in \(AppName.inline()) on the \(device.family.name).")
                    .font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
            }
        }
        .padding()
    }
}

struct StateMessage: View {
    let symbol: String
    let title: String
    var subtitle: String? = nil
    let detail: Text

    var body: some View {
        VStack(spacing: 14) {
            DeviceTitle(symbol: symbol, name: title, subtitle: subtitle)
            detail.font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 360)
        }
        .padding()
    }
}

/// The start screens (no picture yet): a clean page like Apple's own setup screens, white in light mode and black
/// in dark mode. Apple's logo is not allowed in third-party apps, so devices are shown with Apple's device symbols
/// (SF Symbols), which are.
struct StartScreen<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @ViewBuilder let content: () -> Content

    var body: some View {
        ZStack {
            colorScheme == .dark ? Color.black : Color.white
            content()
        }
    }
}

/// A large device symbol, the device's name and a small line under it ("iPhone Device").
struct DeviceTitle: View {
    let symbol: String
    let name: String
    let subtitle: String?

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 72, weight: .thin))
                .foregroundStyle(.primary)
                .padding(.bottom, 6)
            Text(name).font(.title2.weight(.semibold))
            if let subtitle { Text(subtitle).font(.callout).foregroundStyle(.secondary) }
        }
    }
}

/// The camera as a small rounded picture in a corner; drag it to another corner.
struct CameraPiP: View {
    let device: DeviceController
    @AppStorage("cameraCorner") private var corner = 3 // 0 top left, 1 top right, 2 bottom left, 3 bottom right
    @State private var drag: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            let width = max(110, geo.size.width * 0.22)
            let aspect = device.cameraSize.height > 0 ? device.cameraSize.width / device.cameraSize.height : 4 / 3
            let size = CGSize(width: width, height: width / aspect)
            let inset: CGFloat = 14
            let x = corner % 2 == 0 ? inset + size.width / 2 : geo.size.width - inset - size.width / 2
            let y = corner < 2 ? inset + size.height / 2 : geo.size.height - inset - size.height / 2
            CameraView(device: device, mirrored: device.mirrorPreview && device.cameraPosition == .front)
                .frame(width: size.width, height: size.height)
                .overlay(
                    Color.white.opacity(0.001)
                        .gesture(DragGesture()
                            .onChanged { drag = $0.translation }
                            .onEnded { v in
                                let p = CGPoint(x: x + v.translation.width, y: y + v.translation.height)
                                corner = (p.x < geo.size.width / 2 ? 0 : 1) + (p.y < geo.size.height / 2 ? 0 : 2)
                                drag = .zero
                            })
                )
                .shadow(radius: 6)
                .position(x: x + drag.width, y: y + drag.height)
                .animation(.spring(duration: 0.3), value: corner)
        }
    }
}

/// Pairing: a device that asks is answered here (Allow, after checking the number). Otherwise the steps, the devices
/// nearby with Pair, and the 6-digit code as the fallback.
struct PairingView: View {
    static let windowID = "pairing"
    @Environment(MacModel.self) private var model
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow
    /// In its own window (Pair New Device) rather than inside the device list.
    let isWindow: Bool
    @State private var copied = false
    /// "iPad is paired", shown for a moment before the window closes.
    @State private var justPaired: String?

    /// Debug builds only, for screenshots with nothing personal in them: launched with `-DMDemoPairing YES`, the
    /// window shows a demo Mac ("Studio Mac" at 192.168.1.20) and a fixed code, and the QR code holds only those.
    private var demo: PairLink? {
        #if DEBUG
        guard UserDefaults.standard.bool(forKey: "DMDemoPairing") else { return nil }
        return PairLink(name: "Studio Mac", id: "00000000-0000-0000-0000-000000000000", code: "246813",
                        hosts: ["192.168.1.20"], port: 48310)
        #else
        return nil
        #endif
    }

    var body: some View {
        Group {
            if let name = justPaired {
                VStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green)
                    Text("\(name) is paired").font(.title2.bold())
                }
                .frame(maxWidth: .infinity, minHeight: 200)
            } else if let approval = model.incomingApproval {
                ApprovalPrompt(approval: approval)
            } else {
                steps
            }
        }
        .padding(24)
        .onChange(of: model.lastPaired?.at) { _, _ in
            // Paired (code, QR or approval): say so for a second, then close and show the device list.
            guard isWindow, let name = model.lastPaired?.name else { return }
            justPaired = name
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.2))
                justPaired = nil
                dismissWindow(id: Self.windowID)
                model.showList { openWindow(id: MainWindow.listWindowID) }
            }
        }
    }

    private var steps: some View {
        VStack(spacing: 18) {
            Text("Pair Your iPhone or iPad").font(.title2.bold())
            VStack(alignment: .leading, spacing: 8) {
                Step(1, Text("On the iPhone or iPad, open \(AppName.inline()) and tap Scan QR Code, or scan the code with the Camera app."))
                Step(2, Text("Or tap \(demo?.name ?? MacModel.macName) in the app, or click Pair next to the device below."))
                Step(3, Text("When asked, check that both show the same number, then allow it."))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 22) {
                if let link = demo ?? model.pairLink { QRCodeView(text: link.url.absoluteString) }
                codeBox
            }
            if demo == nil {
                AvailableDevicesList()
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Available").font(.headline)
                    Text("Open \(AppName.inline()) on an iPhone or iPad nearby to see it here.").font(.body).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if isWindow {
                HStack { Spacer(); Button("Done") { dismissWindow(id: Self.windowID) }.controlSize(.large) }
            }
        }
        .onAppear { model.ensurePairingCode() }
        .task {
            // A fresh code and QR code whenever this one was used or expired while the window is open; after 5 wrong
            // tries only New Code makes one (so nobody nearby can keep guessing).
            while !Task.isCancelled {
                if !model.pairing.lockedOut { model.ensurePairingCode() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// The same one-time code as in the QR code, to type on the device (Enter a Code there).
    private var codeBox: some View {
        VStack(spacing: 8) {
            Text("Or enter this code").font(.body).foregroundStyle(.secondary)
            if let code = demo?.code ?? model.pairingCode {
                Text(ApprovalPairing.spaced(code))
                    .font(.system(size: 40, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
            } else {
                Text("Too many wrong codes.").font(.body.weight(.semibold))
            }
            if let expiry = demo == nil ? model.pairingExpiry : Date().addingTimeInterval(600) {
                Text("Works once, expires \(expiry, style: .relative).").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(copied ? "Copied" : "Copy", systemImage: "doc.on.doc") {
                    if let code = demo?.code ?? model.pairingCode { copyToPasteboard(code); copied = true }
                }
                .disabled(model.pairingCode == nil)
                Button("New Code") { model.openPairing(); copied = false }
            }
            .buttonBorderShape(.capsule)
        }
    }
}

/// A numbered step with a hanging indent: wrapped lines start under the text, not under the number.
struct Step: View {
    let number: Int
    let text: Text
    init(_ number: Int, _ text: Text) { self.number = number; self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text("\(number).").monospacedDigit().frame(width: 18, alignment: .trailing)
            text.fixedSize(horizontal: false, vertical: true)
        }
        .font(.body)
    }
}

/// "Pair iPad? Make sure both show 482 913" with Allow and Don't Allow, for a device that picked this Mac.
struct ApprovalPrompt: View {
    @Environment(MacModel.self) private var model
    let approval: IncomingApproval

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: approval.family?.symbol ?? "ipad.and.iphone")
                .font(.system(size: 56, weight: .thin))
            Text("Pair \(model.displayName(unpairedId: approval.request.deviceId, name: approval.request.deviceName, model: approval.request.model ?? ""))?")
                .font(.title2.bold())
            Text("Make sure both show").font(.body).foregroundStyle(.secondary)
            Text(ApprovalPairing.spaced(approval.number))
                .font(.system(size: 44, weight: .semibold, design: .monospaced))
            HStack(spacing: 12) {
                Button("Don't Allow") { model.answer(approval, allow: false) }
                    .keyboardShortcut(.cancelAction)
                Button("Allow") { model.answer(approval, allow: true) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
    }
}

func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

// MARK: Window

/// Real NSWindow setup: full-size content, transparent title bar, no title, opaque bezel-coloured background (the
/// rounded device and its shadow are the window's shape, and window buttons only on hover.
/// Size: the device at `zoom` Mac points per device point (1 = real size), plus bezel and strip, shrunk to fit the
/// screen if needed. Rotation keeps the scale and the window's centre; moving to a smaller display refits it.
/// A live resize by the user becomes the new zoom (aspect ratio kept).
struct WindowChrome: NSViewRepresentable {
    let deviceSize: CGSize
    let zoom: CGFloat
    let showButtons: Bool
    let stripHeight: CGFloat
    let bezel: CGFloat
    /// Remembers the window's position per device (the first window of a device; AppKit allows one per name).
    let autosaveName: String?
    let onUserZoom: (CGFloat) -> Void

    @MainActor
    final class Coordinator {
        var configured = false
        var applied: (size: CGSize, zoom: CGFloat)?
        /// Set while the app itself resizes the window (animated resizes also post live-resize notifications).
        var programmaticUntil = Date.distantPast
        var userResizing = false
        var observers: [NSObjectProtocol] = []
        var current: WindowChrome?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.current = self
        let me = self
        // The window may not exist yet on the first update; a still screen (Android) brings no later update, so try
        // again shortly.
        func configure(attempt: Int) {
            guard let window = view.window else {
                if attempt < 20 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { configure(attempt: attempt + 1) } }
                return
            }
            if !coordinator.configured {
                coordinator.configured = true
                window.styleMask.insert(.fullSizeContentView)
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                // Clear outside the SwiftUI shape (one continuous rounded shape draws the window, like iPhone
                // Mirroring); the shadow follows that shape.
                window.isOpaque = false
                window.backgroundColor = .clear
                window.collectionBehavior.insert(.fullScreenNone)
                window.hasShadow = true
                window.isMovableByWindowBackground = true
                window.toolbar = nil
                coordinator.observers = [
                    NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main) { _ in
                        MainActor.assumeIsolated { if let c = coordinator.current { c.apply(to: window, keepCenter: true, coordinator: coordinator) } }
                    },
                    NotificationCenter.default.addObserver(forName: NSWindow.willStartLiveResizeNotification, object: window, queue: .main) { _ in
                        MainActor.assumeIsolated { coordinator.userResizing = Date() > coordinator.programmaticUntil }
                    },
                    NotificationCenter.default.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window, queue: .main) { _ in
                        MainActor.assumeIsolated {
                            defer { coordinator.userResizing = false }
                            // Only a resize the user dragged becomes the zoom; the app's own resizes never do.
                            guard coordinator.userResizing, Date() > coordinator.programmaticUntil,
                                  let c = coordinator.current, c.deviceSize.width > 0 else { return }
                            let screenWidth = window.frame.width - 2 * c.bezel
                            let z = max(0.3, min(3, screenWidth / c.deviceSize.width))
                            traceInput("window: user resize, zoom \(String(format: "%.2f", z))")
                            coordinator.applied = (c.deviceSize, z)
                            c.onUserZoom(z)
                        }
                    },
                ]
            }
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(kind)?.isHidden = !me.showButtons
            }
            if let name = me.autosaveName, window.frameAutosaveName != name {
                window.setFrameAutosaveName(name) // false if another window uses it; then this one just keeps its frame
            }
            window.invalidateShadow() // the shape changes when the toolbar shows or hides
            // Again once the 0.2 s show/hide animation has ended, so the shadow never keeps the toolbar's outline.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { window.invalidateShadow() }
            if let applied = coordinator.applied, applied.size == me.deviceSize, abs(applied.zoom - me.zoom) < 0.001 { return }
            let firstTime = coordinator.applied == nil
            me.apply(to: window, keepCenter: !firstTime, coordinator: coordinator)
        }
        DispatchQueue.main.async { configure(attempt: 0) }
    }

    /// Content size for a zoom, shrunk to the screen's visible area (with a margin) when needed.
    static func contentSize(device: CGSize, zoom: CGFloat, bezel: CGFloat, strip: CGFloat, visible: CGSize) -> CGSize {
        guard device.width > 0, device.height > 0 else { return CGSize(width: 760, height: 560) }
        let margin: CGFloat = 24
        let maxW = visible.width - 2 * margin, maxH = visible.height - 2 * margin
        var z = zoom
        let fit = min((maxW - 2 * bezel) / device.width, (maxH - 2 * bezel - strip) / device.height)
        if fit > 0 { z = min(z, fit) }
        return CGSize(width: (device.width * z + 2 * bezel).rounded(), height: (device.height * z + 2 * bezel + strip).rounded())
    }

    func apply(to window: NSWindow, keepCenter: Bool, coordinator: Coordinator) {
        let visible = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = Self.contentSize(device: deviceSize, zoom: zoom, bezel: bezel, strip: stripHeight, visible: visible.size)
        coordinator.applied = (deviceSize, zoom)
        window.contentAspectRatio = size
        let old = window.frame
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        if keepCenter {
            frame.origin = NSPoint(x: old.midX - frame.width / 2, y: old.midY - frame.height / 2)
        } else {
            frame.origin = NSPoint(x: visible.midX - frame.width / 2, y: visible.midY - frame.height / 2)
        }
        // Stay on the screen.
        frame.origin.x = min(max(frame.origin.x, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        coordinator.programmaticUntil = Date().addingTimeInterval(1.0)
        traceInput("window: device \(Int(deviceSize.width))x\(Int(deviceSize.height)) pt, zoom \(String(format: "%.2f", zoom)), content \(Int(size.width))x\(Int(size.height)) on a \(Int(visible.width))x\(Int(visible.height)) screen")
        window.setFrame(frame, display: true, animate: keepCenter)
        window.invalidateShadow()
    }
}

/// Reports the hosting NSWindow once it exists; the returned closure runs when that window closes.
struct WindowReporter: NSViewRepresentable {
    let onWindow: @MainActor (NSWindow) -> (@MainActor () -> Void)?

    final class ReporterView: NSView {
        var onWindow: (@MainActor (NSWindow) -> (@MainActor () -> Void)?)?
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window, let closed = onWindow?(window) else { return }
            observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                MainActor.assumeIsolated { closed() }
            }
        }
    }

    func makeNSView(context: Context) -> ReporterView {
        let view = ReporterView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ view: ReporterView, context: Context) { view.onWindow = onWindow }
}

/// Dragging here moves the window (the bezel and the title strip).
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
        override var mouseDownCanMoveWindow: Bool { true }
    }

    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Shows the strip while the pointer is in the window's top band (strip height plus 12 pt, in screen coordinates),
/// also when the window is not active. State based: mouseMoved and a 0.2 s timer both compare NSEvent.mouseLocation
/// with the band, so the strip cannot get stuck hidden. It hides only after 0.6 s outside the band, never while a
/// menu is open.
struct HoverTracker: NSViewRepresentable {
    @Binding var hovering: Bool

    func makeNSView(context: Context) -> TrackerView {
        let view = TrackerView()
        view.onChange = { value in if hovering != value { hovering = value } }
        return view
    }

    func updateNSView(_ view: TrackerView, context: Context) {
        view.onChange = { value in if hovering != value { hovering = value } }
    }

    final class TrackerView: NSView {
        var onChange: ((Bool) -> Void)?
        private var menuOpen = false
        private var shown = false
        private var outsideSince: Date?
        private var timer: Timer?
        private var observers: [NSObjectProtocol] = []

        /// Strip (28 pt) plus 12 pt.
        static let band: CGFloat = 40

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            timer?.invalidate()
            guard let window else { return }
            window.acceptsMouseMovedEvents = true
            observers = [
                NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.menuOpen = true; self?.evaluate() }
                },
                NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.menuOpen = false; self?.evaluate() }
                },
            ]
            let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.evaluate() } }
            RunLoop.main.add(t, forMode: .common) // keeps running during menus and live resize
            timer = t
        }

        override func removeFromSuperview() {
            timer?.invalidate()
            super.removeFromSuperview()
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        }

        override func mouseEntered(with event: NSEvent) { evaluate() }
        override func mouseMoved(with event: NSEvent) { evaluate() }
        override func mouseExited(with event: NSEvent) { evaluate() }
        override func hitTest(_ point: NSPoint) -> NSView? { nil } // watches only, never takes clicks

        /// The top band of the window, in screen coordinates.
        private var bandInScreen: NSRect? {
            guard let window else { return nil }
            let f = window.frame
            return NSRect(x: f.minX, y: f.maxY - Self.band, width: f.width, height: Self.band)
        }

        private func evaluate() {
            guard let band = bandInScreen else { return }
            let inside = band.contains(NSEvent.mouseLocation) && window?.isVisible == true
            if inside || menuOpen {
                outsideSince = nil
                if !shown { shown = true; onChange?(true) }
            } else if shown {
                if outsideSince == nil { outsideSince = Date() }
                if let since = outsideSince, Date().timeIntervalSince(since) >= 0.6 {
                    shown = false
                    outsideSince = nil
                    onChange?(false)
                }
            }
        }
    }
}

/// Rotate choices (menu, context menu).
struct RotateMenuItems: View {
    let device: DeviceController

    var body: some View {
        ForEach(MirrorHowlKit.InterfaceOrientation.allCases, id: \.self) { o in
            Button(o.title) { device.rotate(to: o) }
        }
    }
}

/// Two icons: what the main view shows. Choosing Camera starts the camera only if it is off.
struct ScreenCameraSwitch: View {
    let device: DeviceController

    var body: some View {
        let cameraShown = device.mainView == .camera && device.hasCamera
        HStack(spacing: 0) {
            segment(device.family.symbol, "Show the screen  \(DeviceShortcut.screenCamera.symbols)", selected: !cameraShown) { device.mainView = .screen }
            segment("video", "Show the camera  \(DeviceShortcut.screenCamera.symbols)", selected: cameraShown) { device.showCamera() }
        }
        .padding(2)
        .background(Color.white.opacity(0.08), in: Capsule())
    }

    private func segment(_ symbol: String, _ help: String, selected: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(selected ? 1 : 0.55))
                .frame(width: 22, height: 18)
                .background(selected ? Color.white.opacity(0.18) : .clear, in: Capsule())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// A quick white flash over the screen after a screenshot.
struct ScreenshotFlash: View {
    let count: Int
    @State private var opacity = 0.0

    var body: some View {
        Color.white.opacity(opacity)
            .allowsHitTesting(false)
            .onChange(of: count) { _, _ in
                opacity = 0.7
                withAnimation(.easeOut(duration: 0.35)) { opacity = 0 }
            }
    }
}

#if DEBUG
/// ⌥⌘D: frames per second, resolution, codec, bit rate, decode time and input queue depth.
struct DebugOverlay: View {
    let device: DeviceController
    @State private var last: (frames: Int, bytes: Int, at: Date)?
    @State private var line = "measuring"

    var body: some View {
        VStack {
            HStack {
                Text(line)
                    .font(.system(size: 11, design: .monospaced))
                    .padding(6)
                    .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                    .foregroundStyle(.green)
                Spacer()
            }
            Spacer()
        }
        .padding(8)
        .allowsHitTesting(false)
        .task {
            while !Task.isCancelled {
                let s = device.streamStats()
                let now = Date()
                if let last {
                    let dt = max(0.001, now.timeIntervalSince(last.at))
                    let fps = Double(s.frames - last.frames) / dt
                    let mbps = Double(s.bytes - last.bytes) * 8 / dt / 1_000_000
                    line = String(format: "%@ %dx%d  %.0f fps  %.1f Mbps  decode %.1f ms\nlatency p50 %.0f ms  p95 %.0f ms  %@\ninput queue %d  last input %@\n%@",
                                  s.codec == .hevc ? "HEVC" : "H.264", Int(s.size.width), Int(s.size.height), fps, mbps,
                                  s.decodeMilliseconds, device.videoLatency.percentile(50) ?? -1, device.videoLatency.percentile(95) ?? -1,
                                  PathKind.friendly(device.pathDescription) + " (\(device.pathDescription)), video over \(device.screenTransport)", device.inputDepth, device.lastInputMilliseconds.map { "\($0) ms" } ?? "none",
                                  device.sound.debugLine)
                }
                last = (s.frames, s.bytes, now)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}
#endif

struct OpenCameraPanelButton: View {
    @Environment(\.openWindow) private var openWindow
    let device: DeviceController?

    var body: some View {
        Button("Camera Settings…") { if let device { openWindow(id: CameraPanel.windowID, value: device.id) } }
            .disabled(device == nil)
    }
}

/// The window's one shape: a continuous rounded rect over the device. While the toolbar shows, the shape reaches up
/// over it with square top corners (the toolbar is a straight bar; only the device below keeps its rounded corners).
struct ChromeShape: Shape {
    var chromeShown: Bool
    var stripHeight: CGFloat
    var cornerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        let top = chromeShown ? rect.minY : rect.minY + stripHeight
        let r = CGRect(x: rect.minX, y: top, width: rect.width, height: rect.maxY - top)
        let radius = min(cornerRadius, r.width / 2, r.height / 2)
        let topRadius = chromeShown ? 0 : radius
        return UnevenRoundedRectangle(topLeadingRadius: topRadius, bottomLeadingRadius: radius,
                                      bottomTrailingRadius: radius, topTrailingRadius: topRadius, style: .continuous)
            .path(in: r)
    }
}
