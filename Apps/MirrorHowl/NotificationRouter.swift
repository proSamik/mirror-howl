import UIKit
import UserNotifications
import MirrorHowlKit

/// Answers Mirror Howl's notifications (ItemNotifications): a tap opens the app on that file, link or text in Files,
/// Received; Open opens the link or the file; Copy copies the text without opening the app. A tap that launched the
/// app waits here until the model is ready.
@MainActor
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationRouter()

    enum Target: Equatable {
        /// A received link or text (`ReceivedShareItem.id`).
        case item(UUID)
        /// A received file, by its name in Received.
        case file(String)
        /// Just the list (the broadcast extension's "open Mirror Howl to receive it").
        case received
    }

    /// Set by the model; a tap that came earlier is handed over then.
    var onShow: ((Target, _ open: Bool) -> Void)? {
        didSet { if let onShow, let p = pending { pending = nil; onShow(p.0, p.1) } }
    }
    private var pending: (Target, Bool)?

    /// At launch, before the first scene: iOS hands a tap that launched the app to the delegate set by then.
    func start() {
        UNUserNotificationCenter.current().delegate = self
        ItemNotifications.registerCategories()
    }

    /// While the app is in front its Files list shows what arrived: no banner then.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions { [] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        let item = (info[ItemNotifications.itemKey] as? String).flatMap(UUID.init(uuidString:))
        let file = info[ItemNotifications.fileKey] as? String
        let action = response.actionIdentifier
        await MainActor.run { self.handle(item: item, file: file, action: action) }
    }

    private func handle(item: UUID?, file: String?, action: String) {
        if action == ItemNotifications.copyAction, let item {
            let store = ReceivedShareItems.decode(UserDefaults.standard.data(forKey: "receivedShareItems"))
            if let text = store.items.first(where: { $0.id == item })?.text { UIPasteboard.general.string = text }
            return
        }
        let target: Target = item.map { .item($0) } ?? file.map { .file($0) } ?? .received
        let open = action == ItemNotifications.openAction
        if let onShow { onShow(target, open) } else { pending = (target, open) }
    }
}
