import AppKit
import LocalAuthentication
import Observation
import MirrorKit

/// Locks the mirror window on the Mac (at launch and after idle time) until Touch ID or the Mac login password,
/// so nobody at an unattended Mac can drive the iPad. Agents keep working through the token-protected MCP server.
@MainActor
@Observable
final class AppLock {
    /// Debug builds (run from Xcode while developing) do not lock unless turned on in Settings: a developer sits at
    /// the Mac, and an idle lock would interrupt long test runs. Release builds lock by default.
    #if DEBUG
    static let lockByDefault = false
    #else
    static let lockByDefault = true
    #endif

    var requireUnlock: Bool = UserDefaults.standard.object(forKey: "requireUnlock") as? Bool ?? AppLock.lockByDefault {
        didSet {
            UserDefaults.standard.set(requireUnlock, forKey: "requireUnlock")
            if !requireUnlock { isLocked = false }
        }
    }
    /// Minutes without mouse or keyboard use in the app before it locks again.
    var idleMinutes: Int = UserDefaults.standard.object(forKey: "idleLockMinutes") as? Int ?? 15 {
        didSet { UserDefaults.standard.set(idleMinutes, forKey: "idleLockMinutes") }
    }
    private(set) var isLocked: Bool
    private(set) var isAuthenticating = false
    var message: String?

    @ObservationIgnored private var lastActivity = Date()
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var timer: Timer?

    init() {
        isLocked = UserDefaults.standard.object(forKey: "requireUnlock") as? Bool ?? AppLock.lockByDefault
        #if DEBUG
        // The demo device (input self-test) runs without a person at the Mac.
        if UserDefaults.standard.string(forKey: "DMDemoBridge") != nil { isLocked = false }
        #endif
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown, .scrollWheel]) { [weak self] event in
            self?.lastActivity = Date()
            return event
        }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIdle() }
        }
    }

    private func checkIdle() {
        guard requireUnlock, !isLocked, idleMinutes > 0 else { return }
        if Date().timeIntervalSince(lastActivity) > Double(idleMinutes) * 60 { isLocked = true }
    }

    func lockNow() { if requireUnlock { isLocked = true } }

    /// Touch ID, or the Mac login password ("Use Password…").
    func unlock() async {
        guard isLocked, !isAuthenticating else { return }
        isAuthenticating = true
        defer { isAuthenticating = false }
        let context = LAContext()
        context.localizedFallbackTitle = "Use Password…"
        do {
            if try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "unlock Device Mirroring") {
                isLocked = false
                message = nil
                lastActivity = Date()
            }
        } catch let error as LAError where error.code == .userCancel || error.code == .appCancel || error.code == .systemCancel {
            message = nil
        } catch {
            FriendlyError.log.error("unlock: \(error.localizedDescription, privacy: .public)")
            message = "Unlocking didn't work. Try again."
        }
    }
}
