import AppKit
import Foundation
import MirrorHowlKit

/// Keeps an iPhone or iPad silent while the Mac plays its sound, like iPhone Mirroring: the device's volume goes to 0
/// with fast touch volume presses when the Mac starts playing it, and the exact level comes back when the Mac stops
/// (sharing stops, the Mac's sound is turned off for it, the device disconnects, or Mirror Howl quits). The Mac still
/// gets full sound: ReplayKit's app audio does not follow the device's volume (measured on iPadOS 27.2).
///
/// The device app reports the volume while it is in front (`AppState.volume`; the broadcast extension reads a stale
/// value, measured on iPadOS 27.2): the Mac opens the app to start sharing, so the level is known then. `SpeakerMute`
/// decides the presses. The level to put back is stored until it is put back, so a crash or a lost connection is
/// repaired once the device is reachable.
extension DeviceSound {
    /// The device should be silent now.
    var wantsDeviceSilent: Bool {
        guard let device, device.family.isApple, keepSilent, on, device.hasScreen, device.broadcastSendsSound else { return false }
        return true
    }

    /// The speaker button's menu and Settings.
    func setKeepSilent(_ value: Bool) {
        guard value != keepSilent else { return }
        keepSilent = value
        UserDefaults.standard.set(value, forKey: LiveSoundSettings.silentKey(deviceId))
        updateSpeaker()
    }

    /// The setting changed: every device follows it again.
    func followSilentSetting() {
        UserDefaults.standard.removeObject(forKey: LiveSoundSettings.silentKey(deviceId))
        keepSilent = LiveSoundSettings.keepDeviceSilent
        updateSpeaker()
    }

    /// The device app told its volume (while in front: when it comes to the front, and when the volume changes).
    func deviceVolumeReported(_ volume: Double) {
        let v = min(1, max(0, volume))
        if deviceVolume.map({ abs($0 - v) > 0.001 }) ?? true {
            soundLog.info("\(self.device?.name ?? self.deviceId, privacy: .public): device volume \(String(format: "%.4f", v), privacy: .public)")
        }
        deviceVolume = v
        deviceVolumeAt = Date()
        updateSpeaker()
    }

    /// Sharing ended or the connection dropped: put the level back after a moment, unless sharing comes back at once
    /// (a short reconnect should not make the device loud and silent again).
    func speakerAfterDetach() {
        guard speaker.isActive else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.updateSpeaker()
            if self?.speaker.isActive == true { self?.scheduleSpeakerRetry() }
        }
    }

    /// Presses toward what `SpeakerMute` says now. Nothing while presses are going out.
    func updateSpeaker() {
        guard let device, device.family.isApple, !speakerBusy else { return }
        let silent = wantsDeviceSilent
        guard silent || speaker.isActive else { deviceHeldSilent = false; return }
        // Presses need fast touch; until then the level to put back stays stored.
        guard device.fastTouchReady, let control = try? device.control() else {
            if !silent { scheduleSpeakerRetry() }
            return
        }
        let before = speaker
        // To start: the level the app reported in the last 10 minutes (it reports when the Mac opens it to share).
        // Afterwards only a report newer than the last presses counts; without one the device is where the presses
        // left it.
        let volume: Double?
        if !speaker.isActive {
            volume = Date().timeIntervalSince(deviceVolumeAt) < 600 ? deviceVolume : nil
        } else {
            volume = deviceVolumeAt > speakerPressedAt ? deviceVolume : nil
        }
        let action = speaker.next(silent: silent, volume: volume)
        if speaker != before { saveSpeaker() }
        deviceHeldSilent = speaker.isActive && speaker.silentConfirmed && !speaker.personTookOver
        let (button, count): (DeviceButton, Int)
        switch action {
        case .none: return
        case .down(let n): (button, count) = (.volumeDown, n)
        case .up(let n): (button, count) = (.volumeUp, n)
        }
        speakerBusy = true
        let name = device.name
        soundLog.info("\(name, privacy: .public): device volume \(button == .volumeDown ? "down" : "up", privacy: .public) \(count) steps (\(silent ? "silent while the Mac plays" : "putting the level back", privacy: .public), was \(before.saved.map { String(format: "%.3f", $0) } ?? "-", privacy: .public), now \(self.deviceVolume.map { String(format: "%.3f", $0) } ?? "unknown", privacy: .public))")
        Task { @MainActor [weak self] in
            var failed = false
            for _ in 0..<count {
                do { try await control.press(button) } catch { failed = true; break }
                try? await Task.sleep(for: .milliseconds(80))
            }
            guard let self else { return }
            // Reports of the levels on the way (the app sees each press) may still be arriving: count only later ones.
            self.speakerPressedAt = Date().addingTimeInterval(1)
            if failed, !silent {
                self.speaker = before // not put back yet: keep it and try again
                self.saveSpeaker()
                self.scheduleSpeakerRetry()
            }
            try? await Task.sleep(for: .milliseconds(1200))
            self.speakerBusy = false
            self.updateSpeaker()
        }
    }

    func saveSpeaker() {
        let key = LiveSoundSettings.speakerKey(deviceId)
        if speaker.isActive, let data = try? JSONEncoder().encode(speaker) {
            UserDefaults.standard.set(data, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Every 3 s while a level waits to be put back and the device should not be silent: once fast touch is back
    /// (after a disconnect, or at the next launch after a crash), it is put back.
    func scheduleSpeakerRetry() {
        guard speakerRetry == nil else { return }
        speakerRetry = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, self.speaker.isActive, !self.wantsDeviceSilent else { self?.speakerRetry = nil; return }
                self.updateSpeaker()
            }
        }
    }

    /// For the window and agents.
    var silentText: String? {
        guard let device, device.family.isApple else { return nil }
        if deviceHeldSilent { return "\(device.family.name) speaker muted while the Mac plays" }
        if speaker.personTookOver { return "\(device.family.name) volume left as you set it" }
        return nil
    }
}

/// Mirror Howl quits: put every held level back first (waits up to 5 s; the presses take about 0.1 s each).
@MainActor
enum DeviceSpeakerRestore {
    private static let sounds = NSHashTable<DeviceSound>.weakObjects()
    private static var observer: NSObjectProtocol?

    static func track(_ sound: DeviceSound) {
        sounds.add(sound)
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { restoreAllBeforeQuit() }
        }
    }

    private static func restoreAllBeforeQuit() {
        var jobs: [(DeviceControl, Int, String)] = []
        for sound in sounds.allObjects where sound.speaker.isActive {
            guard let device = sound.device, device.fastTouchReady, let control = try? device.control() else { continue } // stored: put back next time
            var copy = sound.speaker
            let fresh = sound.deviceVolumeAt > sound.speakerPressedAt ? sound.deviceVolume : nil
            if case .up(let n) = copy.next(silent: false, volume: fresh), n > 0 {
                jobs.append((control, n, sound.deviceId))
            }
            sound.speaker = copy
        }
        guard !jobs.isEmpty else { return }
        let done = DispatchSemaphore(value: 0)
        let work = jobs
        Task.detached {
            var finished: [String] = []
            for (control, n, id) in work {
                var ok = true
                for _ in 0..<n {
                    do { try await control.press(.volumeUp) } catch { ok = false; break }
                    try? await Task.sleep(for: .milliseconds(80))
                }
                if ok { finished.append(id) }
            }
            // Not through the main thread: it waits for this.
            for id in finished { UserDefaults.standard.removeObject(forKey: LiveSoundSettings.speakerKey(id)) }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 5)
    }
}
