import Foundation
import UserNotifications
import MirrorHowlKit

/// Local notifications for what arrives through Mirror Howl (docs/file-sharing.md, "Notifications"). No server and no
/// push: the app posts them while iOS lets it run in the background, and the broadcast extension posts one while the
/// screen is shared and the Mac holds something for the closed app. Nothing is shown unless the person allowed
/// notifications; nothing waits on that.
enum ItemNotifications {
    /// Categories: what the notification's button does.
    static let linkCategory = "mirrorhowl.link"   // Open (the link)
    static let fileCategory = "mirrorhowl.file"   // Open (the file)
    static let textCategory = "mirrorhowl.text"   // Copy
    static let waitingCategory = "mirrorhowl.waiting"
    static let openAction = "mirrorhowl.open"
    static let copyAction = "mirrorhowl.copy"
    /// userInfo: the received link's or text's id (`ReceivedShareItem.id`), or the received file's name in Received.
    static let itemKey = "item"
    static let fileKey = "file"

    /// The buttons (registered by the app; the extension's notifications have none).
    static func registerCategories() {
        let open = UNNotificationAction(identifier: openAction, title: "Open", options: [.foreground])
        let copy = UNNotificationAction(identifier: copyAction, title: "Copy", options: [])
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: linkCategory, actions: [open], intentIdentifiers: []),
            UNNotificationCategory(identifier: fileCategory, actions: [open], intentIdentifiers: []),
            UNNotificationCategory(identifier: textCategory, actions: [copy], intentIdentifiers: []),
            UNNotificationCategory(identifier: waitingCategory, actions: [], intentIdentifiers: []),
        ])
    }

    /// Whether notifications may be shown now (allowed, or allowed quietly).
    static func allowed() async -> Bool {
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        return status == .authorized || status == .provisional || status == .ephemeral
    }

    /// Not asked yet: the app asks the next time it is in front.
    static func notAskedYet() async -> Bool {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .notDetermined
    }

    /// "realme sent you a photo", with its name; tapping opens the app on it in Received.
    static func received(from: String, kind: ItemNoticeKind, name: String, userInfo: [String: String]) async {
        let content = UNMutableNotificationContent()
        content.title = HoldNotices.sentYou(from, kind)
        content.body = name
        content.sound = .default
        content.threadIdentifier = "received"
        switch kind {
        case .link: content.categoryIdentifier = linkCategory
        case .text: content.categoryIdentifier = textCategory
        case .file, .photo: content.categoryIdentifier = fileCategory
        }
        content.userInfo = userInfo
        await post(content)
    }

    /// From the broadcast extension: the Mac holds something for the closed app. "realme sent you a photo. Open Mirror
    /// Howl to receive it."
    static func waiting(_ notice: ItemWaiting) async {
        let content = UNMutableNotificationContent()
        content.title = HoldNotices.sentYou(notice.fromName, notice.kind)
        content.body = [notice.name, HoldNotices.openToReceiveIt].compactMap { $0 }.joined(separator: "\n")
        content.sound = .default
        content.threadIdentifier = "received"
        content.categoryIdentifier = waitingCategory
        await post(content)
    }

    private static func post(_ content: UNMutableNotificationContent) async {
        guard await allowed() else { return }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        do { try await UNUserNotificationCenter.current().add(request) } catch {
            networkLog.error("notification not shown: \(error.localizedDescription, privacy: .public)")
        }
    }
}
