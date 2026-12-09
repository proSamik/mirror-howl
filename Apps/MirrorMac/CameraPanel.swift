import AppKit
import SwiftUI
import MirrorKit

/// Camera Settings: full control of the device camera, like the camera app. Only controls the active camera supports
/// are shown (the device reports them after every change). Opened from the strip's "…" menu, the gear on the camera
/// picture, or Device ▸ Camera Settings.
struct CameraPanel: View {
    static let windowID = "camera-settings"
    @Environment(MacModel.self) private var model
    let deviceId: String?
    @State private var zoom: Double = 1
    @State private var aperture: Double = 4
    @State private var bias: Double = 0
    @State private var torch: Double = 0
    @State private var busy = false
    @State private var iso: Double = 100
    @State private var shutterIndex: Double = 0
    @State private var lens: Double = 0.5
    @State private var temperature: Double = 5500
    @State private var tint: Double = 0
    @State private var presetName = ""

    /// Common shutter speeds (seconds).
    static let shutters: [Double] = [1.0 / 8000, 1.0 / 4000, 1.0 / 2000, 1.0 / 1000, 1.0 / 500, 1.0 / 250, 1.0 / 120, 1.0 / 100, 1.0 / 60, 1.0 / 50,
                                     1.0 / 30, 1.0 / 25, 1.0 / 15, 1.0 / 8, 1.0 / 4, 1.0 / 2]
    static func shutterText(_ s: Double) -> String { s >= 0.5 ? String(format: "%.1f s", s) : "1/\(Int((1 / s).rounded()))" }

    var body: some View {
        let device = deviceId.flatMap { model.device($0) } ?? model.selectedDevice
        Group {
            if let device {
                content(device)
            } else {
                ContentUnavailableView("No device", systemImage: "video.slash", description: Text("Connect an iPhone or iPad first."))
            }
        }
        .frame(width: 380)
        .frame(minHeight: 300)
        .navigationTitle("Camera")
    }

    @ViewBuilder private func content(_ device: DeviceController) -> some View {
        Form {
            if let caps = device.cameraCaps {
                Section {
                    Toggle("Camera on", isOn: Binding(get: { caps.on }, set: { on in run(device) { try await device.setCamera(on: on, position: nil) } }))
                    if caps.lenses.count > 1 {
                        Picker("Lens", selection: Binding(get: { caps.lens }, set: { l in change(device, CameraSettings(lens: l)) })) {
                            ForEach(caps.lenses, id: \.self) { Text($0.title).tag($0) }
                        }
                    }
                    if caps.maxZoom > caps.minZoom {
                        VStack(alignment: .leading) {
                            Text(String(format: "Zoom %.1fx", zoom))
                            Slider(value: $zoom, in: caps.minZoom...caps.maxZoom) { editing in
                                if !editing { change(device, CameraSettings(zoom: zoom, zoomRate: 8)) }
                            }
                            if !caps.zoomSwitchOvers.isEmpty {
                                Text("Lens changes at " + caps.zoomSwitchOvers.map { String(format: "%.1fx", $0) }.joined(separator: ", "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if caps.lens == .front {
                        Toggle("Mirror preview on this Mac", isOn: Bindable(device).mirrorPreview)
                            .help("Only this Mac's preview. The webcam picture is never mirrored.")
                    }
                } header: { Text("Camera") }

                if caps.cinematicSupported || caps.centerStageSupported {
                    Section {
                        if caps.cinematicSupported {
                            Toggle("Cinematic (background blur)", isOn: Binding(get: { caps.cinematic }, set: { on in change(device, CameraSettings(cinematic: on)) }))
                            if caps.cinematic, let lo = caps.minAperture, let hi = caps.maxAperture, hi > lo {
                                VStack(alignment: .leading) {
                                    Text(String(format: "Blur f/%.1f", aperture))
                                    Slider(value: $aperture, in: lo...hi) { editing in if !editing { change(device, CameraSettings(aperture: aperture)) } }
                                    Text("Smaller numbers blur more. Click the picture to choose who stays sharp.").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if caps.centerStageSupported {
                            Toggle("Center Stage", isOn: Binding(get: { caps.centerStage }, set: { on in change(device, CameraSettings(centerStage: on)) }))
                        }
                    } header: { Text("Depth and framing") }
                }

                Section {
                    Button("Video Effects…") { change(device, CameraSettings(showVideoEffects: true)) }
                        .help("Opens the Video Effects panel on the device (Portrait, Studio Light, Reactions, Background).")
                    LabeledContent("Portrait", value: caps.portraitEffectActive ? "On" : "Off")
                    LabeledContent("Studio Light", value: caps.studioLightActive ? "On" : "Off")
                    LabeledContent("Reactions", value: caps.reactionsEnabled ? "On" : "Off")
                    LabeledContent("Background", value: caps.backgroundReplacementActive ? "On" : "Off")
                } header: { Text("Video Effects") } footer: {
                    Text("Apps cannot turn these on themselves. Choose them in the panel on the device.")
                }

                Section {
                    if caps.maxExposureBias > caps.minExposureBias {
                        VStack(alignment: .leading) {
                            Text(String(format: "Exposure %+.1f", bias))
                            Slider(value: $bias, in: caps.minExposureBias...caps.maxExposureBias) { editing in
                                if !editing { change(device, CameraSettings(exposureBias: bias)) }
                            }
                        }
                    }
                    Toggle("Lock focus and exposure", isOn: Binding(get: { caps.focusExposureLocked }, set: { on in change(device, CameraSettings(lockFocusExposure: on)) }))
                    Toggle("Lock white balance", isOn: Binding(get: { caps.whiteBalanceLocked }, set: { on in change(device, CameraSettings(lockWhiteBalance: on)) }))
                    if caps.focusPointSupported || caps.cinematic {
                        Text("Click the camera picture to focus and expose there.").font(.caption).foregroundStyle(.secondary)
                    }
                    if caps.torchSupported {
                        VStack(alignment: .leading) {
                            Text(torch > 0 ? String(format: "Light %d%%", Int(torch * 100)) : "Light off")
                            Slider(value: $torch, in: 0...1) { editing in if !editing { change(device, CameraSettings(torchLevel: torch)) } }
                        }
                    }
                } header: { Text("Focus, exposure and light") }

                Section {
                    Picker("Resolution", selection: Binding(get: { caps.resolution }, set: { r in change(device, CameraSettings(resolution: r)) })) {
                        ForEach(caps.resolutions, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    if caps.frameRates.count > 1 {
                        Picker("Frame rate", selection: Binding(get: { caps.frameRate }, set: { f in change(device, CameraSettings(frameRate: f)) })) {
                            ForEach(caps.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
                        }
                    }
                    if caps.hdrSupported {
                        Toggle("HDR video", isOn: Binding(get: { caps.hdr }, set: { on in change(device, CameraSettings(hdr: on)) }))
                    }
                    if !caps.stabilizationModes.isEmpty {
                        Picker("Stabilization", selection: Binding(get: { caps.stabilization }, set: { m in change(device, CameraSettings(stabilization: m)) })) {
                            Text("Off").tag("off")
                            ForEach(caps.stabilizationModes.filter { $0 != "off" }, id: \.self) { Text(Self.stabilizationTitle($0)).tag($0) }
                        }
                    }
                } header: { Text("Quality") }

                proSection(device, caps)
                toolsSection(device)
                presetsSection(device, caps)

                if let error = caps.error {
                    Section { Text(error).foregroundStyle(.orange) }
                }
            } else {
                Section {
                    if device.isAppConnected {
                        ProgressView("Asking the camera")
                    } else {
                        Text("Open Device Mirroring on \(device.name) to change its camera.").foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(busy)
        .task(id: device.id) {
            _ = try? await device.requestCameraCapabilities()
            sync(device)
        }
        .onChange(of: device.cameraCaps) { _, _ in sync(device) }
    }

    @ViewBuilder private func proSection(_ device: DeviceController, _ caps: CameraCapabilities) -> some View {
        if caps.manualExposureSupported || caps.manualFocusSupported || caps.manualWhiteBalanceSupported || caps.colorSpaces.count > 1 {
            Section {
                if caps.manualExposureSupported {
                    Picker("Exposure", selection: Binding(get: { caps.exposureMode == "manual" ? "manual" : "auto" },
                                                         set: { m in var s = CameraSettings(); s.exposureMode = m; change(device, s) })) {
                        Text("Auto").tag("auto"); Text("Manual").tag("manual")
                    }
                    .pickerStyle(.segmented)
                    if caps.exposureMode == "manual" {
                        VStack(alignment: .leading) {
                            Text("ISO \(Int(iso))")
                            Slider(value: $iso, in: caps.minISO...max(caps.maxISO, caps.minISO + 1)) { e in if !e { var s = CameraSettings(); s.iso = iso; change(device, s) } }
                            let options = Self.shutters.filter { $0 >= caps.minShutter && $0 <= caps.maxShutter }
                            if options.count > 1 {
                                Text("Shutter \(Self.shutterText(options[min(Int(shutterIndex), options.count - 1)]))")
                                Slider(value: $shutterIndex, in: 0...Double(options.count - 1), step: 1) { e in
                                    if !e { var s = CameraSettings(); s.shutter = options[min(Int(shutterIndex), options.count - 1)]; change(device, s) }
                                }
                            }
                        }
                    }
                    LabeledContent("Now", value: String(format: "ISO %d, %@, offset %+.1f EV", Int(caps.iso), Self.shutterText(max(caps.shutter, 1e-6)), caps.exposureOffset))
                        .font(.caption)
                }
                if caps.manualFocusSupported {
                    Picker("Focus", selection: Binding(get: { caps.focusMode }, set: { m in var s = CameraSettings(); s.focusMode = m; change(device, s) })) {
                        Text("Auto").tag("auto"); Text("Manual").tag("manual")
                    }
                    .pickerStyle(.segmented)
                    if caps.focusMode == "manual" {
                        VStack(alignment: .leading) {
                            Text(String(format: "Lens position %.2f (near to far)", lens))
                            Slider(value: $lens, in: 0...1) { e in if !e { var s = CameraSettings(); s.lensPosition = lens; change(device, s) } }
                        }
                        Toggle("Focus peaking", isOn: Bindable(device).cameraTools.peaking)
                    }
                }
                if caps.manualWhiteBalanceSupported {
                    Picker("White balance", selection: Binding(get: { caps.whiteBalanceMode == "manual" ? "manual" : "auto" },
                                                              set: { m in var s = CameraSettings(); s.whiteBalance = m; change(device, s) })) {
                        Text("Auto").tag("auto"); Text("Manual").tag("manual")
                    }
                    .pickerStyle(.segmented)
                    HStack {
                        ForEach(["daylight", "cloudy", "tungsten", "fluorescent"], id: \.self) { p in
                            Button(p.capitalized) { var s = CameraSettings(); s.whiteBalance = p; change(device, s) }
                        }
                    }
                    .controlSize(.small)
                    Button("Set from the picture (gray world)") { var s = CameraSettings(); s.whiteBalance = "grayWorld"; change(device, s) }
                        .controlSize(.small)
                    if caps.whiteBalanceMode == "manual" {
                        VStack(alignment: .leading) {
                            Text("Temperature \(Int(temperature)) K, tint \(Int(tint))")
                            Slider(value: $temperature, in: 2500...9000) { e in if !e { var s = CameraSettings(); s.temperature = temperature; s.tint = tint; change(device, s) } }
                            Slider(value: $tint, in: -100...100) { e in if !e { var s = CameraSettings(); s.temperature = temperature; s.tint = tint; change(device, s) } }
                        }
                    }
                }
                if caps.colorSpaces.count > 1 {
                    Picker("Color", selection: Binding(get: { caps.colorSpace }, set: { c in var s = CameraSettings(); s.colorSpace = c; change(device, s) })) {
                        ForEach(caps.colorSpaces, id: \.self) { Text(Self.colorTitle($0)).tag($0) }
                    }
                }
            } header: { Text("Pro") }
        }
    }

    private func toolsSection(_ device: DeviceController) -> some View {
        Section {
            Toggle("Rule-of-thirds grid", isOn: Bindable(device).cameraTools.grid)
            Toggle("Histogram", isOn: Bindable(device).cameraTools.histogram)
            Toggle("Zebra stripes (clipped highlights)", isOn: Bindable(device).cameraTools.zebra)
            Toggle("Focus peaking", isOn: Bindable(device).cameraTools.peaking)
        } header: { Text("Preview tools on this Mac") } footer: {
            Text("Computed on the Mac from the camera picture. They never change the picture apps receive.")
        }
    }

    private func presetsSection(_ device: DeviceController, _ caps: CameraCapabilities) -> some View {
        Section {
            HStack {
                TextField("Preset name", text: $presetName)
                Button("Save") {
                    let name = presetName.trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty else { return }
                    device.cameraPresets[name] = CameraSettings.preset(from: caps)
                    presetName = ""
                }
                .disabled(presetName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            ForEach(device.cameraPresets.keys.sorted(), id: \.self) { name in
                HStack {
                    Text(name)
                    Spacer()
                    Button("Apply") { if let p = device.cameraPresets[name] { change(device, p) } }
                    Button("Delete", role: .destructive) { device.cameraPresets[name] = nil }
                }
                .buttonStyle(.borderless)
            }
        } header: { Text("Presets") }
    }

    private static func colorTitle(_ c: String) -> String {
        switch c {
        case "sRGB": return "SDR (sRGB)"
        case "P3": return "Wide color (P3)"
        case "HLG": return "HDR (HLG)"
        case "appleLog": return "Apple Log"
        default: return c
        }
    }

    private static func stabilizationTitle(_ mode: String) -> String {
        switch mode {
        case "standard": return "Standard"
        case "cinematic": return "Cinematic"
        case "cinematicExtended": return "Cinematic Extended"
        case "auto": return "Automatic"
        case "lowLatency": return "Low latency"
        default: return mode
        }
    }

    private func sync(_ device: DeviceController) {
        guard let c = device.cameraCaps else { return }
        zoom = c.zoom
        aperture = c.aperture ?? aperture
        bias = c.exposureBias
        torch = c.torchLevel
        iso = c.iso
        lens = c.lensPosition
        if c.temperature > 0 { temperature = c.temperature; tint = c.tint }
        let options = Self.shutters.filter { $0 >= c.minShutter && $0 <= c.maxShutter }
        if let i = options.enumerated().min(by: { abs($0.element - c.shutter) < abs($1.element - c.shutter) })?.offset { shutterIndex = Double(i) }
    }

    private func change(_ device: DeviceController, _ settings: CameraSettings) {
        run(device) {
            let caps = try await device.changeCamera(settings)
            return caps.error
        }
    }

    private func run(_ device: DeviceController, _ action: @escaping @MainActor () async throws -> String?) {
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                if let message = try await action() { device.showToast(message) }
            } catch {
                device.showToast(FriendlyError.text(for: error, device: device.family.name, context: "camera"))
            }
        }
    }
}

/// The gear on the camera picture that opens Camera Settings, plus click-to-focus on the picture.
struct CameraOverlay: View {
    @Environment(\.openWindow) private var openWindow
    let device: DeviceController
    let fill: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topTrailing) {
                Color.white.opacity(0.001)
                    .onTapGesture(coordinateSpace: .local) { p in focus(at: p, in: geo.size) }
                Button { openWindow(id: CameraPanel.windowID, value: device.id) } label: {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(Color.black.opacity(0.45), in: Circle())
                }
                .buttonStyle(.plain)
                .help("Camera Settings")
                .padding(8)
            }
        }
    }

    private func focus(at p: CGPoint, in size: CGSize) {
        let mirrored = device.mirrorPreview && device.cameraPosition == .front
        guard let point = CameraGeometry.picturePoint(viewPoint: .init(x: p.x, y: p.y), viewSize: .init(width: size.width, height: size.height),
                                                      pictureSize: .init(width: device.cameraSize.width, height: device.cameraSize.height),
                                                      fill: fill, mirrored: mirrored) else { return }
        Task { @MainActor in
            do {
                let caps = try await device.changeCamera(CameraSettings(focusPoint: point, exposurePoint: point))
                if let e = caps.error { device.showToast(e) }
            } catch {
                device.showToast(FriendlyError.text(for: error, device: device.family.name, context: "focus"))
            }
        }
    }
}
