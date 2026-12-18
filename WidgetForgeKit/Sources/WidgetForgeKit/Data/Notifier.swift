import Foundation
import CryptoKit
import UserNotifications

/// The notification side of a script data source: `notify(title, body)` posts through
/// `UNUserNotificationCenter`, so a widget can alert on its own — a price crossing a
/// threshold, a finished timer — without the app being open.
///
/// The app and the widget extension pass `WidgetNotifier.system` to their `DataResolver`;
/// the CLI and a standalone MCP server leave it nil, where `notify` is a no-op.
public enum WidgetNotifier {
    /// The default notifier: posts through `UNUserNotificationCenter`.
    public static let system: @Sendable (String, String) -> Void = { title, body in
        post(title: title, body: body)
    }

    private static let requestLock = NSLock()
    private static var didRequest = false

    /// Posts one notification. The identifier derives from the text, so the same message
    /// posted again replaces the earlier one instead of stacking a copy on every refresh.
    ///
    /// The first post also asks macOS for notification permission — lazily, so users who
    /// never write a `notify` call are never prompted. While the user answers the prompt
    /// that first notification is dropped; a condition that still holds re-fires on the
    /// next refresh and goes through.
    public static func post(title: String, body: String) {
        let history = NotificationHistoryStore()
        let preferences = history.preferences()
        guard preferences.enabled else { return }

        requestAuthorizationIfNeeded()
        let content = UNMutableNotificationContent()
        content.title = title
        if !body.isEmpty { content.body = body }
        if preferences.soundEnabled { content.sound = .default }
        let digest = SHA256.hash(data: Data("\(title)\n\(body)".utf8)).map { String(format: "%02x", $0) }.joined()
        let identifier = "wf.notify.\(digest)"
        history.record(WidgetNotificationRecord(id: identifier, title: title, body: body))
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// Asks for permission at most once per process, and only while the user hasn't answered.
    private static func requestAuthorizationIfNeeded() {
        let asked = requestLock.withLock { () -> Bool in
            guard !didRequest else { return true }
            didRequest = true
            return false
        }
        guard !asked else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }
}
