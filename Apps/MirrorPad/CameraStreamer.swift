@preconcurrency import AVFoundation
import Foundation
import os
import MirrorKit

/// The device camera, streamed to the Mac on the camera channel, with full control from the Mac:
/// lens, zoom, Cinematic video (background blur), Center Stage, focus and exposure, light, resolution, frame rate,
/// HDR and stabilization. Everything is applied on the session queue under lockForConfiguration; after every change
/// the camera reports what it can do now (`CameraCapabilities`), so the Mac shows only controls that work.
///
/// Back cameras use the virtual multi-camera device when there is one (triple, dual wide, dual), so zoom goes across
/// the lenses at their real switch-over points; "Ultra Wide", "Wide" and "Telephoto" are zoom stops on it.
final class CameraStreamer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// The simple front/back choice in the device app.
    enum Position: String, CaseIterable, Identifiable, Sendable {
        case front, back
        var id: String { rawValue }
        var label: String { self == .front ? "Front" : "Back" }
        var lens: CameraLens { self == .front ? .front : .backWide }
    }

    private let log = Logger(subsystem: "DeviceMirroring", category: "camera")
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "devicemirroring.camera.session")
    private let outputQueue = DispatchQueue(label: "devicemirroring.camera.output")
    private let lock = NSLock()
    private var encoder = H264Encoder(settings: .init(maxLongEdge: 1280, bitRate: 4_000_000, frameRate: 30, keyframeSeconds: 2))
    private var client: MirrorClient?
    private var configSent = false

    // Session queue only.
    private var device: AVCaptureDevice?
    private var input: AVCaptureDeviceInput?
    private var output: AVCaptureVideoDataOutput?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var lens: CameraLens = .front
    private var resolution: CameraResolution = .hd720
    private var frameRate = 30
    private var lastError: String?
    private var observers: [NSObjectProtocol] = []

    /// Called on the session queue after every start, change and stop.
    var onCapabilities: (@Sendable (CameraCapabilities) -> Void)?
    /// A problem the person may need to fix (camera busy, access off).
    var onProblem: (@Sendable (FriendlyError.Kind) -> Void)?

    override init() {
        super.init()
        bindEncoder()
    }

    private func bindEncoder() {
        let enc = lock.withLock { encoder }
        enc.onConfig = { [weak self] config in
            guard let self, let client = self.lock.withLock({ self.client }) else { return }
            client.sendConfig(config.frame(channel: .camera))
            self.lock.withLock { self.configSent = true }
        }
        enc.onFrame = { [weak self] frame in
            guard let self, let client = self.lock.withLock({ self.client }) else { return }
            guard self.lock.withLock({ self.configSent }) else { enc.requestKeyframe(); return }
            if !client.sendVideo(frame.frame(channel: .camera), isKeyframe: frame.isKeyframe) { enc.requestKeyframe() }
        }
    }

    static func requestAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        default: return false
        }
    }

    // MARK: Start and stop

    /// Starts (or switches to) a lens. Returns a problem, or nil.
    func start(lens: CameraLens, client: MirrorClient) async -> FriendlyError.Kind? {
        guard await Self.requestAccess() else { return .cameraDenied }
        lock.withLock { self.client = client; self.configSent = false }
        return await onSessionQueue { self.configure(lens: lens) }
    }

    func start(position: Position, client: MirrorClient) async -> FriendlyError.Kind? {
        await start(lens: position.lens, client: client)
    }

    func stop() {
        lock.withLock { client = nil }
        sessionQueue.async {
            self.rotationObservation = nil
            if self.session.isRunning { self.session.stopRunning() }
            self.lock.withLock { self.encoder }.invalidate()
            self.report(on: false)
        }
    }

    /// The Mac asked for the config and a keyframe again.
    func resendConfig() { lock.withLock { encoder }.resendConfig() }
    /// UDP loss reported by the Mac (bit rate).
    func reportLoss(percent: Double) { lock.withLock { encoder }.reportLoss(percent: percent) }

    private func onSessionQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { cont in sessionQueue.async { cont.resume(returning: work()) } }
    }

    // MARK: Devices

    /// Back camera: the virtual multi-camera device if any, else the wide camera.
    private static func backDevice() -> AVCaptureDevice? {
        for type in [AVCaptureDevice.DeviceType.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera] {
            if let d = AVCaptureDevice.default(type, for: .video, position: .back) { return d }
        }
        return nil
    }

    /// Lenses this device has.
    static func availableLenses() -> [CameraLens] {
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera],
                                                     mediaType: .video, position: .unspecified).devices
        var lenses: [CameraLens] = []
        if found.contains(where: { $0.position == .front }) { lenses.append(.front) }
        if found.contains(where: { $0.position == .back && $0.deviceType == .builtInWideAngleCamera }) { lenses.append(.backWide) }
        if found.contains(where: { $0.position == .back && $0.deviceType == .builtInUltraWideCamera }) { lenses.append(.backUltraWide) }
        if found.contains(where: { $0.position == .back && $0.deviceType == .builtInTelephotoCamera }) { lenses.append(.backTelephoto) }
        return lenses
    }

    /// Zoom factor on the virtual back device that shows a lens (ultra wide is the minimum, wide the first switch-over,
    /// telephoto the last).
    private func zoomStop(for lens: CameraLens, on d: AVCaptureDevice) -> CGFloat? {
        let stops = d.virtualDeviceSwitchOverVideoZoomFactors.map { CGFloat($0.doubleValue) }
        let types = d.constituentDevices.map(\.deviceType)
        switch lens {
        case .backUltraWide: return types.contains(.builtInUltraWideCamera) ? d.minAvailableVideoZoomFactor : nil
        case .backWide: return types.contains(.builtInUltraWideCamera) ? stops.first : d.minAvailableVideoZoomFactor
        case .backTelephoto: return types.contains(.builtInTelephotoCamera) ? stops.last : nil
        case .front: return nil
        }
    }

    // MARK: Configure

    private func configure(lens newLens: CameraLens) -> FriendlyError.Kind? {
        let wantBack = newLens != .front
        let needNewDevice = device == nil || (device!.position == .front) == wantBack
        if needNewDevice {
            let d = wantBack ? Self.backDevice() : AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
            guard let d, let newInput = try? AVCaptureDeviceInput(device: d) else { return .cameraBusy }
            session.beginConfiguration()
            if let input { session.removeInput(input) }
            for o in session.outputs { session.removeOutput(o) }
            session.sessionPreset = .inputPriority
            // iPad (and any device that supports it) keeps the camera running while the app is in the background.
            if session.isMultitaskingCameraAccessSupported { session.isMultitaskingCameraAccessEnabled = true }
            guard session.canAddInput(newInput) else { session.commitConfiguration(); return .cameraBusy }
            session.addInput(newInput)
            let out = AVCaptureVideoDataOutput()
            out.alwaysDiscardsLateVideoFrames = true
            out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            out.setSampleBufferDelegate(self, queue: outputQueue)
            guard session.canAddOutput(out) else { session.commitConfiguration(); return .cameraBusy }
            session.addOutput(out)
            device = d
            input = newInput
            output = out
            selectFormat(resolution: resolution, frameRate: frameRate, cinematic: false)
            if let c = out.connection(with: .video), c.isVideoMirroringSupported {
                // Never mirrored on the wire: a webcam must send the true image. The Mac mirrors its own preview.
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = false
            }
            session.commitConfiguration()
            watchRotation(d)
            watchProblems()
        }
        lens = newLens
        if wantBack, let d = device, let z = zoomStop(for: newLens, on: d) { setZoom(z, rate: nil) }
        if !session.isRunning { session.startRunning() }
        lock.withLock { encoder }.resendConfig()
        report(on: true)
        return nil
    }

    /// Picks a format with this resolution and frame rate (and Cinematic support when asked), 4:2:0, and makes it active.
    @discardableResult
    private func selectFormat(resolution: CameraResolution, frameRate fps: Int, cinematic: Bool) -> Bool {
        guard let d = device else { return false }
        let candidates = d.formats.filter { f in
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            return Int(max(dims.width, dims.height)) == resolution.longEdge
                && (sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(fps) }
                && (!cinematic || f.isCinematicVideoCaptureSupported)
        }
        guard let format = candidates.first(where: { !$0.isVideoBinned }) ?? candidates.first else { return false }
        do {
            try d.lockForConfiguration()
            d.activeFormat = format
            d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
            d.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
            d.unlockForConfiguration()
        } catch {
            log.error("format: \(error.localizedDescription, privacy: .public)")
            return false
        }
        self.resolution = resolution
        frameRate = fps
        // A bigger picture needs a bigger encoder budget.
        let enc = H264Encoder(settings: .init(maxLongEdge: resolution.longEdge, bitRate: resolution.bitRate(frameRate: fps), frameRate: fps, keyframeSeconds: 2))
        let old = lock.withLock { () -> H264Encoder in let o = encoder; encoder = enc; configSent = false; return o }
        old.invalidate()
        bindEncoder()
        return true
    }

    private func watchRotation(_ d: AVCaptureDevice) {
        let coordinator = AVCaptureDevice.RotationCoordinator(device: d, previewLayer: nil)
        rotationCoordinator = coordinator
        applyRotation(coordinator.videoRotationAngleForHorizonLevelCapture)
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] c, _ in
            guard let self else { return }
            let angle = c.videoRotationAngleForHorizonLevelCapture
            self.sessionQueue.async { self.applyRotation(angle) }
        }
    }

    private func applyRotation(_ angle: CGFloat) {
        guard let connection = output?.connection(with: .video), connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }

    private func watchProblems() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
                guard let self else { return }
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
                let kind = error.map { FriendlyError.classify($0, context: "camera runtime") } ?? .unknown
                self.sessionQueue.async {
                    self.lastError = FriendlyError.message(kind).text
                    self.onProblem?(kind)
                    // Recover quietly: media services were reset; start again.
                    if !self.session.isRunning { self.session.startRunning() }
                    self.report(on: self.session.isRunning)
                }
            },
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] note in
                guard let self else { return }
                let reasonValue = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
                if reasonValue == AVCaptureSession.InterruptionReason.videoDeviceInUseByAnotherClient.rawValue {
                    self.sessionQueue.async {
                        self.lastError = FriendlyError.message(.cameraBusy).text
                        self.onProblem?(.cameraBusy)
                        self.report(on: false)
                    }
                }
            },
            center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.sessionQueue.async { self.lastError = nil; self.report(on: self.session.isRunning) }
            },
        ]
    }

    // MARK: Settings from the Mac

    /// iOS lets this device use the camera in the background (iPad). iPhone pauses it.
    var keepsRunningInBackground: Bool { session.isMultitaskingCameraAccessSupported }

    /// The current state without changing anything.
    func currentCapabilities() async -> CameraCapabilities {
        await onSessionQueue { self.capabilities(on: self.session.isRunning) }
    }

    /// Applies a change and returns the new state. Unsupported parts are skipped and named in `error`.
    func apply(_ settings: CameraSettings) async -> CameraCapabilities {
        await onSessionQueue { self.applyNow(settings) }
    }

    private func applyNow(_ wanted: CameraSettings) -> CameraCapabilities {
        let (s, dropped) = wanted.filtered(by: capabilities(on: session.isRunning))
        var problems = dropped
        if let l = s.lens, l != lens, configure(lens: l) != nil { problems.append("Could not switch to the \(l.title.lowercased()) camera.") }

        if let fps = s.frameRate, fps != frameRate, !selectFormat(resolution: resolution, frameRate: fps, cinematic: input?.isCinematicVideoCaptureEnabled ?? false) {
            problems.append("\(fps) fps is not available at \(resolution.rawValue).")
        }
        if let r = s.resolution, r != resolution, !selectFormat(resolution: r, frameRate: frameRate, cinematic: input?.isCinematicVideoCaptureEnabled ?? false) {
            problems.append("\(r.rawValue) is not available on this camera.")
        }
        if let on = s.cinematic, let input {
            if on && !input.isCinematicVideoCaptureSupported {
                // Pick a format that supports it, then try again.
                _ = selectFormat(resolution: resolution, frameRate: min(frameRate, 30), cinematic: true)
                    || selectFormat(resolution: .hd1080, frameRate: 30, cinematic: true)
            }
            if !on || input.isCinematicVideoCaptureSupported {
                session.beginConfiguration()
                input.isCinematicVideoCaptureEnabled = on
                session.commitConfiguration()
            } else {
                problems.append("Cinematic video is not available on this camera.")
            }
        }
        if let ap = s.aperture, let input, let d = device, d.activeFormat.minSimulatedAperture > 0, input.isCinematicVideoCaptureEnabled {
            input.simulatedAperture = Float(min(max(ap, Double(d.activeFormat.minSimulatedAperture)), Double(d.activeFormat.maxSimulatedAperture)))
        }
        if let cs = s.centerStage, let d = device, d.activeFormat.isCenterStageSupported {
            AVCaptureDevice.centerStageControlMode = .cooperative
            AVCaptureDevice.isCenterStageEnabled = cs
        }

        if let d = device {
            do {
                try d.lockForConfiguration()
                defer { d.unlockForConfiguration() }
                if let z = s.zoom, s.lens == nil || s.lens == lens { setZoomLocked(d, CGFloat(z), rate: s.zoomRate) }
                if let p = s.focusPoint {
                    let sensor = CameraGeometry.sensorPoint(fromPicture: p, rotationAngle: Double(output?.connection(with: .video)?.videoRotationAngle ?? 0))
                    let point = CGPoint(x: sensor.x, y: sensor.y)
                    if input?.isCinematicVideoCaptureEnabled == true {
                        d.setCinematicVideoTrackingFocus(at: point, focusMode: .strong)
                    } else if d.isFocusPointOfInterestSupported {
                        d.focusPointOfInterest = point
                        d.focusMode = d.isFocusModeSupported(.autoFocus) ? .autoFocus : d.focusMode
                    }
                }
                if let p = s.exposurePoint, d.isExposurePointOfInterestSupported {
                    let sensor = CameraGeometry.sensorPoint(fromPicture: p, rotationAngle: Double(output?.connection(with: .video)?.videoRotationAngle ?? 0))
                    d.exposurePointOfInterest = CGPoint(x: sensor.x, y: sensor.y)
                    if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
                }
                if let bias = s.exposureBias { d.setExposureTargetBias(Float(min(max(bias, Double(d.minExposureTargetBias)), Double(d.maxExposureTargetBias)))) }
                if let lockIt = s.lockFocusExposure {
                    if input?.isCinematicVideoCaptureEnabled != true {
                        let focus: AVCaptureDevice.FocusMode = lockIt ? .locked : .continuousAutoFocus
                        if d.isFocusModeSupported(focus) { d.focusMode = focus }
                    }
                    let exposure: AVCaptureDevice.ExposureMode = lockIt ? .locked : .continuousAutoExposure
                    if d.isExposureModeSupported(exposure) { d.exposureMode = exposure }
                }
                if let lockWB = s.lockWhiteBalance {
                    let mode: AVCaptureDevice.WhiteBalanceMode = lockWB ? .locked : .continuousAutoWhiteBalance
                    if d.isWhiteBalanceModeSupported(mode) { d.whiteBalanceMode = mode }
                }
                if let level = s.torchLevel, d.hasTorch {
                    if level <= 0 { if d.isTorchModeSupported(.off) { d.torchMode = .off } }
                    else if d.isTorchAvailable { try d.setTorchModeOn(level: min(Float(level), AVCaptureDevice.maxAvailableTorchLevel)) }
                }
                if let hdr = s.hdr, d.activeFormat.isVideoHDRSupported {
                    d.automaticallyAdjustsVideoHDREnabled = false
                    d.isVideoHDREnabled = hdr
                }
                applyPro(s, to: d, problems: &problems)
            } catch {
                problems.append(FriendlyError.text(for: error, context: "camera settings"))
            }
        }
        if let mode = s.stabilization, let c = output?.connection(with: .video), let m = Self.stabilizationModes[mode] {
            if c.isVideoStabilizationSupported { c.preferredVideoStabilizationMode = m }
        }
        if s.showVideoEffects == true {
            DispatchQueue.main.async { AVCaptureDevice.showSystemUserInterface(.videoEffects) }
        }
        lastError = problems.isEmpty ? nil : problems.joined(separator: " ")
        lock.withLock { encoder }.resendConfig()
        return report(on: session.isRunning)
    }

    /// Manual exposure (ISO, shutter), manual focus (lens position), white balance (manual, presets, gray world) and
    /// color space. Called with the device locked for configuration.
    private func applyPro(_ s: CameraSettings, to d: AVCaptureDevice, problems: inout [String]) {
        let f = d.activeFormat
        if s.exposureMode == "auto" {
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
        } else if s.exposureMode == "manual" || s.iso != nil || s.shutter != nil {
            if d.isExposureModeSupported(.custom) {
                let iso = Float(min(max(s.iso ?? Double(d.iso), Double(f.minISO)), Double(f.maxISO)))
                let seconds = min(max(s.shutter ?? CMTimeGetSeconds(d.exposureDuration), CMTimeGetSeconds(f.minExposureDuration)),
                                  CMTimeGetSeconds(f.maxExposureDuration))
                d.setExposureModeCustom(duration: CMTime(seconds: seconds, preferredTimescale: 1_000_000_000), iso: iso)
            } else {
                problems.append("Manual exposure is not available on this camera.")
            }
        }
        if s.focusMode == "auto" {
            if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
        } else if s.focusMode == "manual" || s.lensPosition != nil {
            if d.isLockingFocusWithCustomLensPositionSupported {
                d.setFocusModeLocked(lensPosition: Float(min(max(s.lensPosition ?? Double(d.lensPosition), 0), 1)))
            } else {
                problems.append("Manual focus is not available on this camera.")
            }
        }
        if let wb = s.whiteBalance {
            switch wb {
            case "auto":
                if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            case "grayWorld":
                if d.isLockingWhiteBalanceWithCustomDeviceGainsSupported { d.setWhiteBalanceModeLocked(with: Self.clamped(d.grayWorldDeviceWhiteBalanceGains, d)) }
            default:
                guard d.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { problems.append("Manual white balance is not available on this camera."); break }
                let current = d.temperatureAndTintValues(for: d.deviceWhiteBalanceGains)
                let kelvin = WhiteBalancePreset.temperatures[wb].map(Float.init) ?? Float(s.temperature ?? Double(current.temperature))
                let tint = WhiteBalancePreset.temperatures[wb] != nil ? 0 : Float(s.tint ?? Double(current.tint))
                let gains = d.deviceWhiteBalanceGains(for: .init(temperature: kelvin, tint: tint))
                d.setWhiteBalanceModeLocked(with: Self.clamped(gains, d))
            }
        }
        if let cs = s.colorSpace, let space = Self.colorSpaces[cs] {
            if f.supportedColorSpaces.contains(space) {
                session.automaticallyConfiguresCaptureDeviceForWideColor = false
                d.activeColorSpace = space
            } else {
                problems.append("\(cs) is not available on this camera.")
            }
        }
    }

    /// White balance gains must stay between 1 and the device's maximum.
    private static func clamped(_ g: AVCaptureDevice.WhiteBalanceGains, _ d: AVCaptureDevice) -> AVCaptureDevice.WhiteBalanceGains {
        let hi = d.maxWhiteBalanceGain
        return .init(redGain: min(max(g.redGain, 1), hi), greenGain: min(max(g.greenGain, 1), hi), blueGain: min(max(g.blueGain, 1), hi))
    }

    static let colorSpaces: [String: AVCaptureColorSpace] = ["sRGB": .sRGB, "P3": .P3_D65, "HLG": .HLG_BT2020, "appleLog": .appleLog]

    private func setZoom(_ z: CGFloat, rate: Double?) {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        setZoomLocked(d, z, rate: rate)
        d.unlockForConfiguration()
    }

    private func setZoomLocked(_ d: AVCaptureDevice, _ z: CGFloat, rate: Double?) {
        var lo = d.minAvailableVideoZoomFactor, hi = min(d.maxAvailableVideoZoomFactor, 15)
        if input?.isCinematicVideoCaptureEnabled == true {
            lo = max(lo, d.activeFormat.videoMinZoomFactorForCinematicVideo)
            hi = min(hi, d.activeFormat.videoMaxZoomFactorForCinematicVideo)
        }
        let target = min(max(z, lo), hi)
        if let rate { d.ramp(toVideoZoomFactor: target, withRate: Float(rate)) } else { d.videoZoomFactor = target }
    }

    static let stabilizationModes: [String: AVCaptureVideoStabilizationMode] = [
        "off": .off, "standard": .standard, "cinematic": .cinematic, "cinematicExtended": .cinematicExtended, "auto": .auto,
        "lowLatency": .lowLatency,
    ]

    // MARK: Capabilities

    @discardableResult
    private func report(on: Bool) -> CameraCapabilities {
        let caps = capabilities(on: on)
        onCapabilities?(caps)
        return caps
    }

    private func capabilities(on: Bool) -> CameraCapabilities {
        var c = CameraCapabilities(on: on, lenses: Self.availableLenses(), lens: lens, error: lastError)
        guard let d = device else { return c }
        let f = d.activeFormat
        let stops = d.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue }
        c.minZoom = Double(d.minAvailableVideoZoomFactor)
        c.maxZoom = Double(min(d.maxAvailableVideoZoomFactor, 15))
        c.zoom = Double(d.videoZoomFactor)
        c.zoomSwitchOvers = stops
        c.cinematicSupported = input?.isCinematicVideoCaptureSupported ?? false || d.formats.contains { $0.isCinematicVideoCaptureSupported }
        c.cinematic = input?.isCinematicVideoCaptureEnabled ?? false
        if f.minSimulatedAperture > 0 {
            c.minAperture = Double(f.minSimulatedAperture)
            c.maxAperture = Double(f.maxSimulatedAperture)
            c.aperture = Double(input?.simulatedAperture ?? f.defaultSimulatedAperture)
        }
        c.centerStageSupported = f.isCenterStageSupported
        c.centerStage = d.isCenterStageActive
        c.portraitEffectActive = d.isPortraitEffectActive
        c.studioLightActive = d.isStudioLightActive
        c.reactionsEnabled = AVCaptureDevice.reactionEffectsEnabled
        c.backgroundReplacementActive = d.isBackgroundReplacementActive
        c.focusPointSupported = d.isFocusPointOfInterestSupported
        c.exposurePointSupported = d.isExposurePointOfInterestSupported
        c.minExposureBias = Double(d.minExposureTargetBias)
        c.maxExposureBias = Double(d.maxExposureTargetBias)
        c.exposureBias = Double(d.exposureTargetBias)
        c.focusExposureLocked = d.exposureMode == .locked
        c.whiteBalanceLocked = d.whiteBalanceMode == .locked
        c.torchSupported = d.hasTorch && d.isTorchAvailable
        c.torchLevel = d.torchMode == .on ? Double(d.torchLevel) : 0
        let longEdges = Set(d.formats.map { f -> Int in
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return Int(max(dims.width, dims.height))
        })
        c.resolutions = CameraResolution.allCases.filter { longEdges.contains($0.longEdge) }
        c.resolution = resolution
        c.frameRates = [24, 25, 30, 48, 50, 60].filter { fps in
            f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(fps) && Double(fps) <= $0.maxFrameRate }
        }
        c.frameRate = frameRate
        c.hdrSupported = f.isVideoHDRSupported
        c.hdr = d.isVideoHDREnabled
        c.stabilizationModes = Self.stabilizationModes.filter { f.isVideoStabilizationModeSupported($0.value) }.map(\.key).sorted()
        if let mode = output?.connection(with: .video)?.preferredVideoStabilizationMode {
            c.stabilization = Self.stabilizationModes.first { $0.value == mode }?.key ?? "off"
        }
        // Pro readouts.
        c.manualExposureSupported = d.isExposureModeSupported(.custom)
        c.exposureMode = d.exposureMode == .custom ? "manual" : d.exposureMode == .locked ? "locked" : "auto"
        c.minISO = Double(f.minISO); c.maxISO = Double(f.maxISO); c.iso = Double(d.iso)
        c.minShutter = CMTimeGetSeconds(f.minExposureDuration); c.maxShutter = CMTimeGetSeconds(f.maxExposureDuration)
        c.shutter = CMTimeGetSeconds(d.exposureDuration)
        c.exposureOffset = Double(d.exposureTargetOffset)
        c.manualFocusSupported = d.isLockingFocusWithCustomLensPositionSupported
        c.focusMode = d.focusMode == .locked && d.isLockingFocusWithCustomLensPositionSupported ? "manual" : "auto"
        c.lensPosition = Double(d.lensPosition)
        c.manualWhiteBalanceSupported = d.isLockingWhiteBalanceWithCustomDeviceGainsSupported
        c.whiteBalanceMode = d.whiteBalanceMode == .locked ? "manual" : "auto"
        let tt = d.temperatureAndTintValues(for: d.deviceWhiteBalanceGains)
        c.temperature = Double(tt.temperature); c.tint = Double(tt.tint)
        c.colorSpaces = Self.colorSpaces.filter { f.supportedColorSpaces.contains($0.value) }.map(\.key).sorted()
        c.colorSpace = Self.colorSpaces.first { $0.value == d.activeColorSpace }?.key ?? "sRGB"

        if lens != .front, let z = zoomStop(for: .backTelephoto, on: d), d.videoZoomFactor >= z { c.lens = .backTelephoto }
        else if lens != .front, let w = zoomStop(for: .backWide, on: d), d.videoZoomFactor < w { c.lens = .backUltraWide }
        else if lens != .front { c.lens = .backWide }
        return c
    }

    // MARK: Frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer), lock.withLock({ client != nil }) else { return }
        // Rotation is applied by the capture connection, so frames are already upright.
        lock.withLock { encoder }.encode(pixelBuffer, pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer), orientation: .up)
    }
}
