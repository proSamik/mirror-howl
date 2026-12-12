import AppKit
import AVFoundation
import SwiftUI
import MirrorHowlKit

/// The recording settings (Settings, Recording), also the defaults for the Record button and the MCP tools.
enum RecordingSettings {
    static let modeKey = "recordingMode"
    static let soundKey = "recordingDeviceSound"
    static let microphoneKey = "recordingMicrophone"

    static var mode: RecordingMode {
        get { UserDefaults.standard.string(forKey: modeKey).flatMap(RecordingMode.init(rawValue:)) ?? .clean }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: modeKey) }
    }
    /// The device's sound. Off by default.
    static var deviceSound: Bool {
        get { UserDefaults.standard.bool(forKey: soundKey) }
        set { UserDefaults.standard.set(newValue, forKey: soundKey) }
    }
    /// The Mac's microphone over Demo recordings. Off by default.
    static var microphone: Bool {
        get { UserDefaults.standard.bool(forKey: microphoneKey) }
        set { UserDefaults.standard.set(newValue, forKey: microphoneKey) }
    }
}

/// How to turn the picture upright, readable from the decoding threads (DeviceFrame.pictureOrientation needs the
/// interface orientation and model, which live on the main actor).
final class PictureTurn: @unchecked Sendable {
    private let lock = NSLock()
    private var interface: MirrorHowlKit.InterfaceOrientation?
    private var model = ""

    func update(interface: MirrorHowlKit.InterfaceOrientation?, model: String) {
        lock.withLock { self.interface = interface; self.model = model }
    }

    func upright(_ tagged: DeviceOrientation) -> DeviceOrientation {
        let (i, m) = lock.withLock { (interface, model) }
        return DeviceFrame.pictureOrientation(tagged: tagged, interface: i, model: m)
    }
}

/// Recordings that are running, so quitting the app finishes their files first.
@MainActor
enum ActiveRecordings {
    private static var sessions: [String: RecordingSession] = [:]
    private static var observer: NSObjectProtocol?

    static func add(_ id: String, _ session: RecordingSession) {
        sessions[id] = session
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { finishAllBeforeQuit() }
        }
    }

    static func remove(_ id: String) { sessions[id] = nil }

    /// The app is quitting: finish every file (waits up to 10 s; writing the end of a movie takes well under one).
    private static func finishAllBeforeQuit() {
        let all = Array(sessions.values)
        sessions = [:]
        guard !all.isEmpty else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            for s in all { _ = await s.stop() }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 10)
    }
}

/// One device's recording: the Record button, the menu item, ⇧⌘R and the MCP tools all come here.
///
/// Clean takes the encoded frames the mirror accepts (H264Decoder.onAccepted) and writes them as they are; Demo takes
/// the decoded pictures (the screen tap), draws them in the device frame with touch marks and encodes on the Mac. The
/// device's sound is asked for with `audioCommand` (only from apps that list the feature), and the Mac's microphone
/// joins Demo recordings when it is on. A reconnect is invisible to the file (the last picture holds over the gap);
/// sharing gone for a minute, the device removed or the app quitting stop it and finish the file.
@MainActor
@Observable
final class DeviceRecording {
    @ObservationIgnored weak var device: DeviceController?
    /// Called with the files of a finished recording (MacModel lists them under Recordings).
    @ObservationIgnored var onSaved: ((RecordingResult, DeviceController) -> Void)?

    private(set) var isRecording = false
    private(set) var isStopping = false
    private(set) var startedAt: Date?
    private(set) var mode: RecordingMode = .clean
    private(set) var sound = false
    private(set) var microphone = false
    /// What to know about the running recording (no sound from this app version, microphone not allowed...).
    private(set) var note: String?

    @ObservationIgnored let turn = PictureTurn()
    @ObservationIgnored private var session: RecordingSession?
    @ObservationIgnored private var mic: MicrophoneCapture?
    @ObservationIgnored private var lastLook: DemoDeviceLook?
    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var screenGoneSince: Date?
    @ObservationIgnored private var touchId = 0
    /// Sound answered by the device on this connection.
    @ObservationIgnored private var soundAnswered = false

    // MARK: Start and stop

    /// The Record button: start with the settings, or stop.
    func toggle() {
        if isRecording { Task { await stop() } } else { start(mode: nil) }
    }

    /// Starts from the UI; problems show as a toast in the device window.
    func start(mode: RecordingMode?) {
        Task {
            do { _ = try await start(mode: mode, sound: nil) }
            catch { device?.showToast(error.localizedDescription, seconds: 6) }
        }
    }

    func start(mode requested: RecordingMode?, sound requestedSound: Bool?) async throws -> RecordingInfo {
        guard let device else { throw HubError.noDevice }
        if isRecording { throw HubError("\(device.name) is already being recorded. Call stop_recording first.") }
        guard device.hasScreen else {
            throw HubError("Share the screen of \(device.name) first (Start Sharing), then record.")
        }
        let mode = requested ?? RecordingSettings.mode
        let wantSound = requestedSound ?? RecordingSettings.deviceSound
        var notes: [String] = []
        var useMic = mode == .demo && RecordingSettings.microphone
        if useMic, !(await MicrophoneCapture.allowed()) {
            useMic = false
            notes.append("No voice-over: allow Mirror Howl in System Settings, Privacy & Security, Microphone.")
        }
        var useSound = wantSound
        if wantSound, !device.broadcastSendsSound {
            useSound = false
            notes.append("No device sound: update Mirror Howl on the \(device.family.name) to record its sound.")
        }
        updateTurn()
        let look = currentLook()
        if mode == .demo, look == nil { throw HubError("No screen picture from \(device.name) yet. Wait for it, then record.") }
        let options = RecordingOptions(mode: mode, deviceSound: useSound, microphone: useMic)
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let s = try RecordingSession(options: options, deviceName: device.name, folder: RecordingNames.folder(), look: look,
                                     pixelsPerPoint: max(1, device.info?.scale ?? 2), dark: dark)
        session = s
        lastLook = look
        let turn = turn
        if mode == .clean {
            device.screenDecoder.onAccepted = { frame, format in s.video(frame, format: format, orientation: turn.upright(frame.orientation)) }
            device.requestScreenKeyframe() // the file starts at a keyframe: ask for one now
        } else {
            if let f = device.screenDecoder.latestFrame { s.picture(f.pixelBuffer, orientation: turn.upright(f.orientation)) }
            device.screenTap.handler = { frame in s.picture(frame.pixelBuffer, orientation: turn.upright(frame.orientation)) }
        }
        if useMic {
            do {
                let m = try MicrophoneCapture { buffer, micros in s.microphone(buffer, micros: micros) }
                m.start()
                mic = m
            } catch {
                notes.append("No voice-over: \(error.localizedDescription)")
            }
        }
        soundAnswered = false
        if useSound { device.sendToBroadcast(.json(.audioCommand, AudioCommand(on: true), channel: .screen)) }
        ActiveRecordings.add(device.id, s)
        self.mode = mode
        sound = useSound
        microphone = mic != nil
        note = notes.isEmpty ? nil : notes.joined(separator: " ")
        startedAt = Date()
        isRecording = true
        screenGoneSince = nil
        watch()
        networkLog.info("\(device.name, privacy: .public): recording \(mode.rawValue, privacy: .public), sound \(useSound), microphone \(self.microphone)")
        return info(recording: true, path: s.writer.currentFile?.path ?? RecordingNames.folder().path, paths: nil, duration: 0)
    }

    /// Stops and finishes the file. `reason`, when the recording stopped by itself, is shown with the result.
    @discardableResult
    func stop(reason: String? = nil) async -> RecordingInfo? {
        guard isRecording, let s = session, let device else { return nil }
        isStopping = true
        defer { isStopping = false }
        device.screenDecoder.onAccepted = nil
        device.screenTap.handler = nil
        if sound { device.sendToBroadcast(.json(.audioCommand, AudioCommand(on: false), channel: .screen)) }
        mic?.stop()
        mic = nil
        watchTask?.cancel()
        watchTask = nil
        let result = await s.stop()
        ActiveRecordings.remove(device.id)
        session = nil
        isRecording = false
        startedAt = nil
        let paths = result.files.map(\.path)
        var notes = [reason, note, result.error.map { "Problem: \($0)" }].compactMap { $0 }
        if sound, !result.hasAudio { notes.append("The device sent no sound.") }
        if result.files.count > 1 { notes.append("Split into \(result.files.count) files: the screen turned or changed size.") }
        if let first = result.files.first {
            onSaved?(result, device)
            device.showToast("Saved \(first.lastPathComponent)", seconds: 8, action: .reveal(first))
        } else {
            notes.append("Nothing was recorded: no picture arrived.")
            device.showToast("Nothing was recorded: no picture arrived.", seconds: 6)
        }
        networkLog.info("\(device.name, privacy: .public): recording saved, \(String(format: "%.1f", result.duration)) s, \(paths.joined(separator: ", "), privacy: .public)")
        let finished = info(recording: false, path: paths.first, paths: paths, duration: result.duration, extra: notes)
        note = nil
        return finished
    }

    private func info(recording: Bool, path: String?, paths: [String]?, duration: Double, extra: [String]? = nil) -> RecordingInfo {
        let text = (extra ?? [note].compactMap { $0 }).joined(separator: " ")
        return RecordingInfo(deviceId: device?.id ?? "", mode: mode, sound: sound, microphone: microphone, recording: recording, path: path,
                             paths: paths, durationSeconds: (duration * 10).rounded() / 10, note: text.isEmpty ? nil : text)
    }

    /// Once a second: screen sharing gone for a minute (not a short reconnect) or the device gone ends the recording.
    private func watch() {
        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.isRecording, !self.isStopping else { return }
                guard let device = self.device else { await self.stop(); return }
                if device.hasScreen { self.screenGoneSince = nil; continue }
                let since = self.screenGoneSince ?? Date()
                self.screenGoneSince = since
                if Date().timeIntervalSince(since) > 60 {
                    await self.stop(reason: "Recording stopped: screen sharing ended.")
                    return
                }
            }
        }
    }

    // MARK: From the device

    /// Every presented screen frame (main actor): keeps the picture's turn and the Demo frame up to date.
    func presented() {
        updateTurn()
        guard isRecording, mode == .demo, let look = currentLook(), look != lastLook else { return }
        lastLook = look
        session?.look(look)
    }

    private func updateTurn() {
        guard let device else { return }
        turn.update(interface: device.interfaceOrientation, model: device.info?.model ?? "")
    }

    private func currentLook() -> DemoDeviceLook? {
        guard let device, let info = device.info, device.hasScreenPicture else { return nil }
        let points = device.deviceSizePoints
        let interface = device.interfaceOrientation ?? (points.width > points.height ? .landscapeRight : .portrait)
        return DemoDeviceLook.from(info: info, uprightPoints: points, interface: interface)
    }

    /// Clicks and drags in the window (device points, as shown).
    func liveTouch(_ events: [LiveTouchEvent]) {
        guard isRecording, mode == .demo, let s = session else { return }
        for e in events {
            switch e {
            case .down(let x, let y):
                touchId += 1
                let id = touchId
                s.touch { $0.down(id: id, at: CGPoint(x: x, y: y), micros: $1) }
            case .move(let x, let y):
                let id = touchId
                s.touch { m, _ in m.move(id: id, to: CGPoint(x: x, y: y)) }
            case .up(let x, let y):
                let id = touchId
                s.touch { $0.up(id: id, at: CGPoint(x: x, y: y), micros: $1) }
            case .cancel:
                let id = touchId
                s.touch { $0.up(id: id, at: nil, micros: $1) }
            }
        }
    }

    /// A tap or swipe an agent sent (any thread).
    nonisolated func agentGesture(_ g: DeviceControl.AgentGesture) {
        Task { @MainActor in
            guard self.isRecording, self.mode == .demo, let s = self.session else { return }
            switch g {
            case .tap(let x, let y, let seconds):
                s.touch { m, now in
                    if seconds > 0.2 {
                        m.swipe(from: CGPoint(x: x, y: y), to: CGPoint(x: x, y: y), micros: now, durationMicros: UInt64(seconds * 1_000_000))
                    } else {
                        m.tap(at: CGPoint(x: x, y: y), micros: now)
                    }
                }
            case .swipe(let fx, let fy, let tx, let ty, let seconds):
                s.touch { $0.swipe(from: CGPoint(x: fx, y: fy), to: CGPoint(x: tx, y: ty), micros: $1, durationMicros: UInt64(seconds * 1_000_000)) }
            }
        }
    }

    /// The broadcast connected again (a reconnect): ask for sound again, the device forgot it.
    func broadcastAttached() {
        guard isRecording, let device else { return }
        soundAnswered = false
        if sound { device.sendToBroadcast(.json(.audioCommand, AudioCommand(on: true), channel: .screen)) }
        if mode == .clean { device.requestScreenKeyframe() }
    }

    /// The running session (thread-safe): the device's sound goes straight to it.
    var currentSession: RecordingSession? { session }

    func audioStatus(_ status: AudioStatus) {
        guard isRecording, let device else { return }
        soundAnswered = true
        if let error = status.error, sound {
            note = error
            device.showToast(error, seconds: 10)
        }
    }
}

// MARK: Views

/// The Record button in the device strip: a record symbol, red with the time while recording. Click to start or stop;
/// its menu picks the mode.
struct RecordStripButton: View {
    let device: DeviceController

    var body: some View {
        let r = device.recording
        Button { r.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: r.isRecording ? "stop.circle.fill" : "record.circle")
                    .font(.system(size: 13.5, weight: .medium))
                if r.isRecording, let start = r.startedAt {
                    TimelineView(.periodic(from: start, by: 1)) { context in
                        Text(Self.clock(context.date.timeIntervalSince(start)))
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
            }
            .foregroundStyle(r.isRecording ? Color.red : Color.white.opacity(0.9))
            .frame(minWidth: 28, minHeight: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!device.hasScreen && !r.isRecording || r.isStopping)
        .help(r.isRecording ? "Stop Recording  ⇧⌘R" : "Record (\(RecordingSettings.mode.title))  ⇧⌘R. Right-click for a mode.")
        .contextMenu { RecordMenuItems(device: device) }
    }

    /// "0:07", "12:34", "1:02:03".
    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Start in a mode, or stop: for the strip's menus and the Device menu.
struct RecordMenuItems: View {
    let device: DeviceController

    var body: some View {
        let r = device.recording
        if r.isRecording {
            Button("Stop Recording") { Task { await r.stop() } }
        } else {
            ForEach(RecordingMode.allCases, id: \.self) { mode in
                Button("Record \(mode.title): \(mode.detail)") { r.start(mode: mode) }
            }
            .disabled(!device.hasScreen)
        }
    }
}

extension RecordingSettings {
    /// The Recording tab of Settings.
    struct View: SwiftUI.View {
        var body: some SwiftUI.View {
            Form { RecordingSettingsSection() }.formStyle(.grouped)
        }
    }
}

/// Settings, Recording.
struct RecordingSettingsSection: View {
    @AppStorage(RecordingSettings.modeKey) private var mode: RecordingMode = .clean
    @AppStorage(RecordingSettings.soundKey) private var sound = false
    @AppStorage(RecordingSettings.microphoneKey) private var microphone = false

    var body: some View {
        Section {
            Picker("Mode", selection: $mode) {
                ForEach(RecordingMode.allCases, id: \.self) { m in Text("\(m.title): \(m.detail)").tag(m) }
            }
            Toggle("Device sound", isOn: $sound)
            Toggle("Mac microphone voice-over (Demo)", isOn: $microphone)
                .disabled(mode != .demo)
            Button("Show Recordings in Finder") {
                let folder = RecordingNames.folder()
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                NSWorkspace.shared.open(folder)
            }
        } header: {
            Text("Recording")
        } footer: {
            Text("Clean saves the screen as the device sends it, without re-encoding (.mov). Demo draws it in the device frame with taps (.mp4). Files go to Movies, Mirror Howl. Android sound comes only from apps that allow capture. The microphone is the Mac's current input.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
