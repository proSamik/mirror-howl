import Foundation
import os
import SystemExtensions

private let migrationLog = Logger(subsystem: "MirrorHowl", category: "migration")

/// Builds before 0.4.0 used other bundle identifiers (app.subclip.mirrorhowl.mac, its camera
/// app.subclip.mirrorhowl.mac.camera). On the first launch of this build, carry their settings over and retire the old
/// camera extension, so the update keeps the Mac's identity, paired devices, MCP token and settings.
enum LegacyMigration {
    static let oldAppIDs = ["app.subclip.mirrorhowl.mac"]
    private static let doneKey = "migratedFromLegacyBundleID"

    /// Copies the old preferences domain into this app's, once, before anything reads UserDefaults.
    /// Keys this app already has are kept.
    static func copyOldDefaults() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: doneKey) == nil else { return }
        for old in oldAppIDs where old != Bundle.main.bundleIdentifier {
            let user = kCFPreferencesCurrentUser, host = kCFPreferencesAnyHost
            guard let keys = CFPreferencesCopyKeyList(old as CFString, user, host) as? [String], !keys.isEmpty,
                  let values = CFPreferencesCopyMultiple(keys as CFArray, old as CFString, user, host) as? [String: Any]
            else { continue }
            var copied = 0
            for (key, value) in values where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
                copied += 1
            }
            migrationLog.info("copied \(copied) settings from \(old, privacy: .public)")
            defaults.set(old, forKey: doneKey)
            return
        }
        defaults.set("", forKey: doneKey)
    }

    /// Asks macOS to remove the old build's camera extension, once. macOS may refuse because the extension belongs to
    /// another app; then it stays until that app is moved to the Trash (README, Updating from 0.3).
    @MainActor static func retireOldCamera() {
        let doneKey = "retiredLegacyCamera"
        guard !UserDefaults.standard.bool(forKey: doneKey) else { return }
        UserDefaults.standard.set(true, forKey: doneKey)
        for old in oldAppIDs {
            let id = old + ".camera"
            guard id != CameraExtensionInstaller.extensionID else { continue }
            let request = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: id, queue: .main)
            request.delegate = RetireDelegate.shared
            OSSystemExtensionManager.shared.submitRequest(request)
        }
    }

    private final class RetireDelegate: NSObject, OSSystemExtensionRequestDelegate, @unchecked Sendable {
        static let shared = RetireDelegate()
        func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                     withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .cancel }
        func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {}
        func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
            migrationLog.info("old camera extension \(request.identifier, privacy: .public) removed")
        }
        func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
            migrationLog.info("old camera extension \(request.identifier, privacy: .public) not removed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
