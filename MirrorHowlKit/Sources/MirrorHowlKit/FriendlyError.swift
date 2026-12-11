import Foundation
import Network
import os

/// The one place that turns errors into short, plain sentences for people. Technical details (NWError, POSIX,
/// OSStatus, AVError codes) go to the log only (subsystem MirrorHowl, category errors), never on screen.
public enum FriendlyError {
    public static let log = Logger(subsystem: "MirrorHowl", category: "errors")

    public enum Kind: Equatable, Sendable {
        case localNetworkBlocked
        case macNotFound
        case wrongCode
        case pairingClosed
        case notPaired
        case versionMismatch
        case cameraDenied
        case cameraBusy
        case photosDenied
        case noSpace(device: String)
        case fileTooBig
        case broadcastStopped
        case stoppedFromMac
        case locked(device: String)
        /// On the device: iOS pauses the camera while the app is in the background (iPhone).
        case cameraPaused
        /// The same, said on the Mac.
        case cameraPausedOnMac(device: String)
        case unknown
    }

    /// What the button next to the message does.
    public enum Action: String, Sendable, Equatable {
        case openSettings, openControlCenter
        /// Try to connect to the Mac again.
        case tryAgain

        /// The button's text (one line).
        public var title: String {
            switch self {
            case .openSettings: return "Open Settings"
            case .openControlCenter: return "Open Control Center"
            case .tryAgain: return "Try Again"
            }
        }
    }

    public struct Message: Equatable, Sendable {
        public var kind: Kind
        public var text: String
        public var action: Action?
        /// Shown at once (the user must act). Otherwise wait about 10 s of failing first.
        public var needsUser: Bool
    }

    /// The message for a problem. `mac` is the paired Mac's name, used where the text names the Mac.
    public static func message(_ kind: Kind, mac: String? = nil) -> Message {
        switch kind {
        case .localNetworkBlocked:
            return Message(kind: kind, text: "Mirror Howl needs Local Network to find your Mac. Turn it on in Settings.", action: .openSettings, needsUser: true)
        case .macNotFound:
            // Local Network is fine here (that has its own kind): the Mac app is closed, the Mac asleep or on another network.
            let name = mac.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 } ?? "your Mac"
            return Message(kind: kind, text: "Can't reach \(name). Open Mirror Howl on the Mac, wake it if it's asleep, and keep both on the same Wi-Fi.",
                           action: .tryAgain, needsUser: false)
        case .wrongCode:
            return Message(kind: kind, text: "That code didn't work. Get a new code on your Mac.", action: nil, needsUser: true)
        case .pairingClosed:
            return Message(kind: kind, text: "Pairing isn't open on your Mac. Choose Pair New Device on the Mac to get a code.", action: nil, needsUser: true)
        case .notPaired:
            return Message(kind: kind, text: "Your Mac doesn't know this device any more. Forget the Mac here and pair again.", action: nil, needsUser: true)
        case .versionMismatch:
            return Message(kind: kind, text: "Update Mirror Howl on your Mac and on this device.", action: nil, needsUser: true)
        case .cameraDenied:
            return Message(kind: kind, text: "Camera access is off.", action: .openSettings, needsUser: true)
        case .cameraBusy:
            return Message(kind: kind, text: "The camera is in use by another app.", action: nil, needsUser: true)
        case .photosDenied:
            return Message(kind: kind, text: "Photos access is off.", action: .openSettings, needsUser: true)
        case .noSpace(let device):
            return Message(kind: kind, text: "Not enough space on this \(device).", action: nil, needsUser: true)
        case .fileTooBig:
            return Message(kind: kind, text: "That file is too big. The limit is 2 GB.", action: nil, needsUser: true)
        case .broadcastStopped:
            return Message(kind: kind, text: "Screen sharing stopped. Tap Start Sharing to start again.", action: nil, needsUser: true)
        case .stoppedFromMac:
            return Message(kind: kind, text: "Screen sharing was stopped from the Mac.", action: nil, needsUser: false)
        case .locked(let device):
            return Message(kind: kind, text: "Unlock your \(device) to continue.", action: nil, needsUser: true)
        case .cameraPaused:
            return Message(kind: kind, text: "Keep this app open to stream the camera.", action: nil, needsUser: true)
        case .cameraPausedOnMac(let device):
            return Message(kind: kind, text: "The \(device) camera pauses when Mirror Howl isn't open. Keep it open on the \(device).", action: nil, needsUser: true)
        case .unknown:
            return Message(kind: kind, text: "Something went wrong. Try again.", action: nil, needsUser: false)
        }
    }

    /// Classifies an error and logs its details. `device` is "iPhone" or "iPad" for wording.
    public static func classify(_ error: Error, device: String = "device", context: String = "") -> Kind {
        let kind = kindOf(error, device: device)
        let ns = error as NSError
        log.error("\(context, privacy: .public) \(ns.domain, privacy: .public) \(ns.code) \(String(describing: error), privacy: .public) -> \(String(describing: kind), privacy: .public)")
        return kind
    }

    /// kDNSServiceErr_PolicyDenied: what Network framework reports (in a connection's or browser's waiting or failed
    /// state) when the person turned off Local Network for this app.
    public static let policyDeniedCode: Int32 = -65570

    /// Whether iOS's Local Network privacy setting blocked a connection or a Bonjour browse. Only the policy-denied DNS
    /// error or a path that says so count: other DNS errors (no such service, timeouts) and refused connections are
    /// what a closed or sleeping Mac gives, with Local Network on.
    public static func isLocalNetworkDenied(_ error: NWError?, unsatisfiedReason: NWPath.UnsatisfiedReason? = nil) -> Bool {
        if unsatisfiedReason == .localNetworkDenied { return true }
        if case .dns(let code)? = error, code == policyDeniedCode { return true }
        return false
    }

    static func kindOf(_ error: Error, device: String) -> Kind {
        if let nw = error as? NWError {
            if isLocalNetworkDenied(nw) { return .localNetworkBlocked }
            switch nw {
            case .dns: return .macNotFound
            case .posix(let code):
                switch code {
                case .ECONNREFUSED, .EHOSTUNREACH, .ENETUNREACH, .ETIMEDOUT, .EHOSTDOWN, .ECONNRESET: return .macNotFound
                case .ENOSPC: return .noSpace(device: device)
                default: return .macNotFound
                }
            default: return .macNotFound
            }
        }
        let ns = error as NSError
        switch ns.domain {
        case NSCocoaErrorDomain where ns.code == NSFileWriteOutOfSpaceError: return .noSpace(device: device)
        case NSPOSIXErrorDomain where ns.code == Int(ENOSPC): return .noSpace(device: device)
        case "AVFoundationErrorDomain":
            // -11852 application not authorized; -11804 device already used by another session; -11819 media services reset.
            if ns.code == -11852 { return .cameraDenied }
            if ns.code == -11804 || ns.code == -11819 { return .cameraBusy }
            return .unknown
        case "com.apple.ReplayKit.RPRecordingErrorDomain":
            return .broadcastStopped
        default:
            break
        }
        if let f = error as? FileTransferError { return kind(fromText: f.message, device: device) }
        return .unknown
    }

    /// Classifies a reason sent by the other side (the Mac's pairing and goodbye texts) or our own transfer errors.
    public static func kind(fromText text: String, device: String = "device") -> Kind {
        let t = text.lowercased()
        if t.contains("wrong code") || t.contains("code didn't work") || t.contains("too many wrong codes") || t.contains("expired") { return .wrongCode }
        if t.contains("pairing is not open") || t.contains("pairing isn't open") { return .pairingClosed }
        if t.contains("does not know this") || t.contains("doesn't know this") || t.contains("forgot") { return .notPaired }
        if t.contains("protocol") || t.contains("update both") { return .versionMismatch }
        if t.contains("stopped from the mac") { return .stoppedFromMac }
        if t.contains("2 gb") || t.contains("too big") || t.contains("larger than") { return .fileTooBig }
        if t.contains("space") { return .noSpace(device: device) }
        return .unknown
    }

    /// Plain text for any error: our own `HubError` messages are already plain; everything else is classified.
    public static func text(for error: Error, device: String = "device", context: String = "") -> String {
        if let hub = error as? HubError { return hub.message }
        return message(classify(error, device: device, context: context)).text
    }
}

/// When the device app tells the person it can't reach the paired Mac, and what the Mac row says meanwhile. A Mac app
/// that restarts is back in about 9 s, so nothing is said for `quietPeriod`; a blocked Local Network is said at once.
public enum ReconnectNotice {
    /// How long a reconnect stays quiet ("connecting…") before the problem is shown.
    public static let quietPeriod: TimeInterval = 15

    /// Whether to show `kind` now: the person must act, asked to connect (Try Again), or the Mac has been away for
    /// longer than a restart takes.
    public static func shouldShow(_ kind: FriendlyError.Kind, failingFor seconds: TimeInterval, userAsked: Bool) -> Bool {
        if FriendlyError.message(kind).needsUser || userAsked { return true }
        return seconds >= quietPeriod
    }

    /// The paired Mac's status line. `problem` is the connection problem being shown, if any. It names the state
    /// only: the banner says why and what to do.
    public static func rowStatus(connected: Bool, problem: FriendlyError.Kind?) -> String {
        if connected { return "Paired, connected" }
        switch problem {
        case .localNetworkBlocked?: return "Paired, Local Network off"
        case .notPaired?: return "Paired, not accepted"
        case .versionMismatch?: return "Paired, update needed"
        case nil: return "Paired, connecting…"
        default: return "Paired, Mac not found"
        }
    }
}
