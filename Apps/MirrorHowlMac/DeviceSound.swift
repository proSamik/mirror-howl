import AppKit
import os
import SwiftUI
import MirrorHowlKit

let soundLog = Logger(subsystem: "MirrorHowl", category: "sound")

/// Settings, Devices: "Play device sound on Mac" (on by default). Each window's speaker button turns it on or off for
/// that device; changing the setting applies it to every device again.
enum LiveSoundSettings {
    static let key = "playDeviceSoundOnMac"

    static var playOnMac: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
    static func onKey(_ id: String) -> String { "deviceSound.on.\(id)" }
    /// Keep iPhones and iPads silent while the Mac plays their sound. Off by default: the device's volume is changed
    /// only when the person turns this on (here for all devices, or in a device's speaker menu for that one).
    static let silentKey = "keepDeviceSilentWhileMacPlays"
    static var keepDeviceSilent: Bool {
        get { UserDefaults.standard.object(forKey: silentKey) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: silentKey) }
    }
    static func silentKey(_ id: String) -> String { "deviceSilent.on.\(id)" }
    /// The level to put back (SpeakerMute, JSON), kept until it is put back.
    static func speakerKey(_ id: String) -> String { "deviceSilent.state.\(id)" }
    static func volumeKey(_ id: String) -> String { "deviceSound.volume.\(id)" }
}

/// Where a device's sound goes, readable from the network threads: the live player and, while one runs, the
/// recording. One stream from the device feeds both.
final class DeviceSoundRoutes: @unchecked Sendable {
    static let shared = DeviceSoundRoutes()
    private let lock = NSLock()
    private var players: [String: LiveAudioPlayer] = [:]
    private var recordings: [String: RecordingSession] = [:]

    func setPlayer(_ player: LiveAudioPlayer?, for id: String) { lock.withLock { players[id] = player } }
    func setRecording(_ session: RecordingSession?, for id: String) { lock.withLock { recordings[id] = session } }

    /// A run of sound from the device (on its connection's queue).
    func deliver(_ frame: AudioFrame, from id: String) {
        let (player, recording) = lock.withLock { (players[id], recordings[id]) }
        player?.enqueue(frame)
        recording?.deviceAudio(frame)
    }
}

/// One device's sound on the Mac, like iPhone Mirroring: while the screen is shared, the Mac asks the device for its
/// sound (`audioCommand`) and plays it live on the current output. Muting stops asking (the device stops capturing
/// and sending, which saves battery and Wi-Fi). A recording with sound uses the same stream.
@MainActor
@Observable
final class DeviceSound {
    enum State: Equatable {
        /// Turned off (or the screen is not shared).
        case off
        /// Asked for; no sound arrived lately (nothing plays on the device, or the app forbids capture).
        case waiting
        case playing
        /// The device's Mirror Howl is too old to send sound.
        case needsUpdate
        /// Android: the app may not capture sound yet (the microphone permission).
        case needsPermission
        case failed(String)
    }

    @ObservationIgnored weak var device: DeviceController?
    let deviceId: String
    @ObservationIgnored let player: LiveAudioPlayer

    /// Sound on for this device (the speaker button). Remembered per device; the setting when never set.
    private(set) var on: Bool
    /// This device's volume on the Mac, 0...1 (a gain on its sound; the Mac's volume is never changed).
    private(set) var volume: Double

    /// Sets this device's volume on the Mac, 0...1 (remembered per device).
    func setVolume(_ value: Double) {
        let v = min(1, max(0, value.isFinite ? value : 1))
        guard v != volume else { return }
        volume = v
        player.volume = Float(v)
        UserDefaults.standard.set(v, forKey: LiveSoundSettings.volumeKey(deviceId))
    }
    private(set) var state: State = .off
    /// Sound arrives this late after the device played it (p50 over the last few seconds), ms.
    private(set) var latencyMs: Int?

    /// Keep the device silent while the Mac plays its sound (iPhone and iPad; DeviceSpeaker.swift). Per device, the
    /// setting when never set.
    var keepSilent: Bool
    /// The device is held silent now (its volume brought to 0 by the Mac).
    var deviceHeldSilent = false
    /// The device's volume as its app last reported it (while in front), 0...1, and when.
    @ObservationIgnored var deviceVolume: Double?
    @ObservationIgnored var deviceVolumeAt = Date.distantPast
    /// When the last volume presses went out.
    @ObservationIgnored var speakerPressedAt = Date.distantPast
    @ObservationIgnored var speaker = SpeakerMute()
    @ObservationIgnored var speakerBusy = false
    @ObservationIgnored var speakerRetry: Task<Void, Never>?

    /// What was last asked of the current broadcast connection.
    @ObservationIgnored private var requested = false
    @ObservationIgnored private var recordingWantsSound = false
    @ObservationIgnored private var lastAsk = Date.distantPast
    @ObservationIgnored private var latency = RollingStats(capacity: 10)
    @ObservationIgnored private var lastLog = Date.distantPast
    @ObservationIgnored private var lastOnsetLogged: UInt64 = 0
    @ObservationIgnored private var lastStopLogged: UInt64 = 0
    @ObservationIgnored private var lastFramesReceived = 0
    @ObservationIgnored private var monitor: Task<Void, Never>?

    init(deviceId: String) {
        self.deviceId = deviceId
        player = LiveAudioPlayer(name: deviceId)
        let defaults = UserDefaults.standard
        on = defaults.object(forKey: LiveSoundSettings.onKey(deviceId)) as? Bool ?? LiveSoundSettings.playOnMac
        let v = defaults.object(forKey: LiveSoundSettings.volumeKey(deviceId)) as? Double ?? 1
        volume = min(1, max(0, v))
        keepSilent = defaults.object(forKey: LiveSoundSettings.silentKey(deviceId)) as? Bool ?? LiveSoundSettings.keepDeviceSilent
        player.volume = Float(volume)
        player.setEnabled(on)
        if let data = defaults.data(forKey: LiveSoundSettings.speakerKey(deviceId)), let saved = try? JSONDecoder().decode(SpeakerMute.self, from: data) {
            speaker = saved // left from a crash or a lost connection: put back once the device is reachable
        }
        DeviceSoundRoutes.shared.setPlayer(player, for: deviceId)
        DeviceSpeakerRestore.track(self)
        if speaker.isActive { scheduleSpeakerRetry() }
    }

    // MARK: Controls

    /// The speaker button, the Device menu, set_device_sound.
    func setOn(_ value: Bool) {
        guard value != on else { return }
        on = value
        UserDefaults.standard.set(value, forKey: LiveSoundSettings.onKey(deviceId))
        player.setEnabled(value)
        soundLog.info("\(self.device?.name ?? self.deviceId, privacy: .public): sound on the Mac \(value ? "on" : "off", privacy: .public)")
        sync()
        updateSpeaker()
    }

    func toggle() { setOn(!on) }

    /// The setting changed: every device follows it again.
    func followSetting() {
        UserDefaults.standard.removeObject(forKey: LiveSoundSettings.onKey(deviceId))
        let value = LiveSoundSettings.playOnMac
        guard value != on else { return }
        on = value
        player.setEnabled(value)
        sync()
        updateSpeaker()
    }

    /// A recording with the device's sound started or stopped: it needs the stream even while muted.
    func recordingWantsSound(_ wants: Bool, session: RecordingSession?) {
        recordingWantsSound = wants
        DeviceSoundRoutes.shared.setRecording(wants ? session : nil, for: deviceId)
        sync()
    }

    // MARK: Connection

    /// A broadcast connection came (a new share, a reconnect or a path switch): it starts with sound off.
    func broadcastAttached() {
        requested = false
        player.flush()
        state = .off
        // Ask on the next turn, after the Mac's authResult: the device turns sound off when its connection becomes
        // ready, so a command sent before that is forgotten.
        Task { @MainActor [weak self] in self?.sync() }
        startMonitor()
    }

    func broadcastDetached() {
        requested = false
        player.flush()
        state = .off
        speakerAfterDetach()
        latency = RollingStats(capacity: 10)
        latencyMs = nil
    }

    /// Asks the device for sound when it is wanted and stops asking when not.
    func sync() {
        guard let device else { return }
        guard device.hasScreen else { state = .off; return }
        guard device.broadcastSendsSound else {
            state = on ? .needsUpdate : .off
            return
        }
        let want = on || recordingWantsSound
        if want != requested {
            requested = want
            lastAsk = Date()
            device.sendToBroadcast(.json(.audioCommand, AudioCommand(on: want), channel: .screen))
            soundLog.info("\(device.name, privacy: .public): asked for sound \(want ? "on" : "off", privacy: .public)")
        }
        if !on { state = .off } else if state == .off { state = .waiting }
    }

    /// The device's answer to `audioCommand`.
    func status(_ status: AudioStatus) {
        soundLog.info("\(self.device?.name ?? "", privacy: .public): device says sound \(status.on ? "on" : "off", privacy: .public)\(status.error.map { ": " + $0 } ?? "", privacy: .public)")
        device?.recording.audioStatus(status)
        guard on else { return }
        if let error = status.error {
            let permission = status.reason == AudioStatus.reasonPermission
                || (device?.family.isApple == false && error.localizedCaseInsensitiveContains("microphone"))
            state = permission ? .needsPermission : .failed(error)
            soundLog.info("\(self.device?.name ?? "", privacy: .public): no sound: \(error, privacy: .public)")
        } else if status.on, state != .playing {
            state = .waiting
        }
    }

    // MARK: Watching

    /// Once a second while the screen is shared: playing or waiting, the latency, and asking again after the
    /// Android permission was given (the phone says nothing when that happens).
    private func startMonitor() {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let device = self.device, device.hasScreen else { self?.monitor = nil; return }
                self.tick(device)
            }
        }
    }

    private func tick(_ device: DeviceController) {
        player.setClockOffset(device.deviceClockOffset)
        updateSpeaker()
        let s = player.stats
        let fresh = s.lastArrivalMicros > 0 && MonoClock.nowMicros() &- s.lastArrivalMicros < 1_500_000
        if on, requested {
            switch state {
            case .waiting where fresh, .needsPermission where fresh, .failed where fresh: state = .playing
            case .playing where !fresh: state = .waiting
            case .needsPermission where Date().timeIntervalSince(lastAsk) > 3:
                lastAsk = Date()
                device.sendToBroadcast(.json(.audioCommand, AudioCommand(on: true), channel: .screen))
            default: break
            }
        }
        if fresh, s.lastPlayedMacMicros > 0,
           let ms = device.deviceToMacMilliseconds(deviceMicros: s.lastPlayedDeviceMicros, macMicros: s.lastPlayedMacMicros), ms > -100, ms < 5000 {
            latency.add(ms)
            latencyMs = latency.percentile(50).map { Int($0.rounded()) }
        }
        // Click tests: each onset's device-to-speaker time.
        for o in s.onsets where o.macMicros > lastOnsetLogged {
            lastOnsetLogged = o.macMicros
            let ms = device.deviceToMacMilliseconds(deviceMicros: o.deviceMicros, macMicros: o.macMicros) ?? -1
            soundLog.info("\(device.name, privacy: .public): sound onset at mac \(o.macMicros) us, device to speaker \(Int(ms)) ms")
        }
        for t in s.stops where t > lastStopLogged {
            lastStopLogged = t
            soundLog.info("\(device.name, privacy: .public): sound stop at mac \(t) us")
        }
        if Date().timeIntervalSince(lastLog) >= 5, s.framesReceived != lastFramesReceived {
            lastLog = Date()
            lastFramesReceived = s.framesReceived
            soundLog.info("\(device.name, privacy: .public): \(self.debugLine, privacy: .public)")
        }
    }

    /// "sound Playing on the Mac, latency p50 92 ms (video p50 70 ms), buffer 48/50 ms, ... level in 0.31 out 0.31".
    var debugLine: String {
        let s = player.stats
        let video = device?.videoLatency.percentile(50) ?? -1
        return String(format: "sound %@, latency p50 %.0f ms (video p50 %.0f ms), buffer %.0f/%.0f ms, %d underruns, dropped %.0f ms, output %.0f ms, %d Hz, %d runs, gap max %.0f ms, arrival age %.0f to %.0f ms (floor %.0f), level in %.2f out %.2f",
                      stateText, latency.percentile(50) ?? -1, video, s.bufferedMilliseconds, s.targetMilliseconds, s.underruns,
                      s.droppedMilliseconds, s.outputLatencyMilliseconds, s.sourceSampleRate, s.framesReceived, s.arrivalGapMilliseconds, s.arrivalAgeMin ?? -1, s.arrivalAgeMax ?? -1, s.ageFloorMilliseconds ?? -1, s.inputPeak, s.peak)
    }

    // MARK: For people and agents

    var stateText: String {
        switch state {
        case .off: return on ? "On (plays while the screen is shared)" : "Off"
        case .waiting: return "On, waiting for sound"
        case .playing:
            // The device's own delay (iPadOS adds some after another app used audio) cannot be shortened here.
            if let floor = player.stats.ageFloorMilliseconds, floor > 300 {
                return String(format: "Playing on the Mac, %.1f s behind: the %@ delays its sound. Stop and start sharing to catch up.",
                              floor / 1000, device?.family.name ?? "device")
            }
            return "Playing on the Mac"
        case .needsUpdate: return "Update Mirror Howl on the \(device?.family.name ?? "device") to hear its sound"
        case .needsPermission: return Self.permissionHint
        case .failed(let why): return why
        }
    }

    static let permissionHint = "Allow sound in Mirror Howl on the phone"

    var info: DeviceSoundInfo {
        DeviceSoundInfo(on: on, volume: (volume * 100).rounded() / 100, live: state == .playing, state: stateText,
                        latencyMs: state == .playing ? latencyMs : nil,
                        deviceSilent: device?.family.isApple == true ? deviceHeldSilent : nil)
    }

    /// set_device_sound.
    func set(on: Bool?, volume: Double?) -> DeviceSoundInfo {
        if let volume { setVolume(volume) }
        if let on { setOn(on) }
        return info
    }

    var symbol: String {
        guard on else { return "speaker.slash" }
        if volume < 0.01 { return "speaker" }
        return volume < 0.34 ? "speaker.wave.1" : volume < 0.67 ? "speaker.wave.2" : "speaker.wave.3"
    }
}

// MARK: Views

/// The speaker button in the window's strip: click to turn the device's sound on or off; right-click or the arrow
/// for the volume.
struct SoundStripButton: View {
    let device: DeviceController
    @State private var showVolume = false

    var body: some View {
        let sound = device.sound
        Button { sound.toggle() } label: {
            Image(systemName: sound.symbol)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(sound.on ? 0.9 : 0.55))
                .frame(width: 28, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(sound.on ? "Sound on the Mac: \(sound.stateText). Click to mute; right-click for the volume."
                       : "Play \(device.name)'s sound on the Mac. Right-click for the volume.")
        .contextMenu {
            Button(sound.on ? "Mute Sound on Mac" : "Play Sound on Mac") { sound.toggle() }
            Button("Volume…") { showVolume = true }
        }
        .popover(isPresented: $showVolume, arrowEdge: .bottom) { SoundVolumePanel(device: device).padding(14) }
    }
}

/// Sound on or off and the volume slider (the strip's popover).
struct SoundVolumePanel: View {
    let device: DeviceController

    var body: some View {
        let sound = device.sound
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Play \(device.family.name) sound on Mac", isOn: Binding(get: { sound.on }, set: { sound.setOn($0) }))
            HStack(spacing: 8) {
                Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                Slider(value: Binding(get: { sound.volume }, set: { sound.setVolume($0) }), in: 0...1)
                Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
            }
            .disabled(!sound.on)
            if device.family.isApple {
                Toggle("Keep the \(device.family.name) silent while the Mac plays", isOn: Binding(get: { sound.keepSilent }, set: { sound.setKeepSilent($0) }))
            }
            Text(sound.stateText).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            if let silent = sound.silentText { Text(silent).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        }
        .frame(width: 280)
    }
}

/// The Device menu and the strip's "…" menu.
struct SoundMenuItems: View {
    let device: DeviceController?

    var body: some View {
        if let device {
            let sound = device.sound
            Button(sound.on ? "Mute Sound on Mac" : "Play Sound on Mac") { sound.toggle() }
            Menu("Sound Volume on Mac") {
                ForEach([1.0, 0.75, 0.5, 0.25], id: \.self) { v in
                    Toggle("\(Int(v * 100))%", isOn: Binding(get: { abs(sound.volume - v) < 0.01 }, set: { if $0 { sound.setVolume(v) } }))
                }
            }
            .disabled(!sound.on)
            if device.family.isApple {
                Toggle("Keep \(device.family.name) Silent While the Mac Plays", isOn: Binding(get: { sound.keepSilent }, set: { sound.setKeepSilent($0) }))
            }
        } else {
            Button("Play Sound on Mac") {}.disabled(true)
        }
    }
}

/// One line at the top of the window when the device could send sound but may not yet (Android's permission), so it
/// is not just silent.
struct SoundHint: View {
    let device: DeviceController

    var body: some View {
        VStack {
            if device.hasScreen, device.sound.state == .needsPermission {
                Label(DeviceSound.permissionHint, systemImage: "speaker.badge.exclamationmark")
                    .font(.callout)
                    .lineLimit(1)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 10)
                    .transition(.opacity)
                    .help("On the phone, open Mirror Howl and tap Allow Sound. Android needs the microphone permission to capture other apps' sound; nothing is recorded from the microphone.")
            }
            Spacer()
        }
        .animation(.easeInOut(duration: 0.25), value: device.sound.state)
    }
}

/// Settings, Devices.
struct LiveSoundSettingsSection: View {
    @Environment(MacModel.self) private var model
    @AppStorage(LiveSoundSettings.key) private var playOnMac = true
    @AppStorage(LiveSoundSettings.silentKey) private var keepSilent = false

    var body: some View {
        Section {
            Toggle("Play device sound on Mac", isOn: $playOnMac)
                .onChange(of: playOnMac) { for d in model.devices { d.sound.followSetting() } }
            Toggle("Keep iPhone and iPad silent while the Mac plays", isOn: $keepSilent)
                .onChange(of: keepSilent) { for d in model.devices { d.sound.followSilentSetting() } }
                .disabled(!playOnMac)
        } footer: {
            Text("While a device shares its screen, the sound of what plays on it (videos, music, games) plays on this Mac's current output, as with iPhone Mirroring. The device keeps playing too unless you turn on Keep silent, here for all iPhones and iPads or in a window's speaker menu for one: then the Mac turns its volume to 0 and puts the same level back when sharing stops, the Mac's sound is turned off for it, it disconnects or Mirror Howl quits. Each window's speaker button turns the sound on or off for that device and sets its volume. Android plays only apps that allow capture, after you tap Allow Sound in Mirror Howl on the phone.")
        }
    }
}

#if DEBUG
/// Debug builds: a flash test for sound and picture together. A page on the device that flashes white and clicks at
/// the same moment shows the picture's flash here and the click in DeviceSound's onset log line; the difference of
/// their Mac times is how far sound and picture are apart. Reads one pixel in the middle of each shown frame.
enum FlashProbe {
    nonisolated(unsafe) private static var bright = false

    @MainActor static func check(_ frame: DecodedFrame, device: DeviceController) {
        let b = frame.pixelBuffer
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let planar = CVPixelBufferIsPlanar(b)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(b, 0) : CVPixelBufferGetBaseAddress(b) else { return }
        let w = planar ? CVPixelBufferGetWidthOfPlane(b, 0) : CVPixelBufferGetWidth(b)
        let h = planar ? CVPixelBufferGetHeightOfPlane(b, 0) : CVPixelBufferGetHeight(b)
        let row = planar ? CVPixelBufferGetBytesPerRowOfPlane(b, 0) : CVPixelBufferGetBytesPerRow(b)
        let px = planar ? 1 : 4
        let p = base.assumingMemoryBound(to: UInt8.self)
        let luma = Int(p[(h / 2) * row + (w / 2) * px + (planar ? 0 : 1)])
        if !bright, luma > 200 {
            bright = true
            let now = MonoClock.nowMicros()
            let ms = device.deviceToMacMilliseconds(deviceMicros: frame.capturedMicros, macMicros: now) ?? -1
            soundLog.info("\(device.name, privacy: .public): picture flash at mac \(now) us, device to screen \(Int(ms)) ms")
        } else if bright, luma < 60 {
            bright = false
        }
    }
}
#endif
