import Foundation
import Network
import os

/// The one place that turns errors into short, plain sentences for people. Technical details (NWError, POSIX,
/// OSStatus, AVError codes) go to the log only (subsystem DeviceMirroring, category errors), never on screen.
public enum FriendlyError {
    public static let log = Logger(subsystem: "DeviceMirroring", category: "errors")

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
        case agentBridgeUnreachable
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
    }

    public struct Message: Equatable, Sendable {
        public var kind: Kind
        public var text: String
        public var action: Action?
        /// Shown at once (the user must act). Otherwise wait about 10 s of failing first.
        public var needsUser: Bool
    }

    public static func message(_ kind: Kind) -> Message {
        switch kind {
        case .localNetworkBlocked:
            return Message(kind: kind, text: "Device Mirroring can't see your Mac. Turn on Local Network in Settings.", action: .openSettings, needsUser: true)
        case .macNotFound:
            return Message(kind: kind, text: "Can't find your Mac. Make sure both are on the same Wi-Fi.", action: nil, needsUser: false)
        case .wrongCode:
            return Message(kind: kind, text: "That code didn't work. Get a new code on your Mac.", action: nil, needsUser: true)
        case .pairingClosed:
            return Message(kind: kind, text: "Pairing isn't open on your Mac. Choose Pair New Device on the Mac to get a code.", action: nil, needsUser: true)
        case .notPaired:
            return Message(kind: kind, text: "Your Mac doesn't know this device any more. Forget the Mac here and pair again.", action: nil, needsUser: true)
        case .versionMismatch:
            return Message(kind: kind, text: "Update Device Mirroring on your Mac and on this device.", action: nil, needsUser: true)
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
            return Message(kind: kind, text: "Screen sharing stopped. Tap Share Screen to start again.", action: nil, needsUser: true)
        case .stoppedFromMac:
            return Message(kind: kind, text: "Screen sharing was stopped from the Mac.", action: nil, needsUser: false)
        case .agentBridgeUnreachable:
            return Message(kind: kind, text: "The Agent Bridge isn't running. Start it from your Mac.", action: nil, needsUser: false)
        case .locked(let device):
            return Message(kind: kind, text: "Unlock your \(device) to continue.", action: nil, needsUser: true)
        case .cameraPaused:
            return Message(kind: kind, text: "Keep this app open to stream the camera.", action: nil, needsUser: true)
        case .cameraPausedOnMac(let device):
            return Message(kind: kind, text: "The \(device) camera pauses when Device Mirroring isn't open. Keep it open on the \(device).", action: nil, needsUser: true)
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

    static func kindOf(_ error: Error, device: String) -> Kind {
        if let nw = error as? NWError {
            switch nw {
            case .dns: return .localNetworkBlocked
            case .posix(let code):
                switch code {
                case .EPERM, .EACCES, .ENETDOWN: return .localNetworkBlocked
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
        case NSURLErrorDomain:
            return [NSURLErrorCannotConnectToHost, NSURLErrorTimedOut, NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
                    NSURLErrorCannotFindHost].contains(ns.code) ? .agentBridgeUnreachable : .unknown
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
