import AgentStatusCore
import AppKit
import Foundation
import UserNotifications

@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    private let onClickNotification: (String?, FocusTarget?) -> Void
    private var isAvailable = false
    private(set) var authStatus: UNAuthorizationStatus = .notDetermined

    init(onClickNotification: @escaping (String?, FocusTarget?) -> Void) {
        self.onClickNotification = onClickNotification
        super.init()

        // UNUserNotificationCenter requires running from a valid .app bundle
        if Bundle.main.bundleURL.pathExtension == "app" {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            isAvailable = true
            refreshAuthorizationStatus()
        }
    }

    func refreshAuthorizationStatus() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let status = settings.authorizationStatus
            Task { @MainActor [weak self] in
                self?.authStatus = status
            }
        }
    }

    func requestAuthorizationIfNeeded() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refreshAuthorizationStatus()
            }
        }
    }

    var authStatusLabel: String {
        switch authStatus {
        case .authorized, .provisional, .ephemeral: return "macOS Permission: Allowed"
        case .denied: return "macOS Permission: Denied (click below)"
        case .notDetermined: return "macOS Permission: Not Requested Yet"
        @unknown default: return "macOS Permission: Unknown"
        }
    }

    func post(for event: StatusEvent) {
        guard isAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "\(event.status.emoji) \(event.status.label) — \(event.agent) · \(event.project)"
        if let subtitle = event.subtitle, !subtitle.isEmpty {
            content.subtitle = subtitle
        }
        if let detail = event.detail, !detail.isEmpty {
            content.body = detail
        } else {
            content.body = "Click to focus \(event.project)"
        }
        // Sound is handled by our own SoundPlayer (Volume/Style) so we don't double-ding
        content.sound = nil

        var info: [String: String] = ["eventId": event.id]
        if let bundleId = event.focus?.bundleId { info["bundleId"] = bundleId }
        if let itermId = event.focus?.itermSessionId { info["itermSessionId"] = itermId }
        if let tmuxPane = event.focus?.tmuxPane { info["tmuxPane"] = tmuxPane }
        content.userInfo = info

        let request = UNNotificationRequest(
            identifier: "agent-status-\(event.id)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { _ in }
    }

    func openSystemNotificationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // Show banners even if AgentStatus is active
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list])
    }

    // Clicking a notification banner clears that event and focuses the terminal/app
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let eventId = userInfo["eventId"] as? String
        let bundleId = userInfo["bundleId"] as? String
        let itermSessionId = userInfo["itermSessionId"] as? String
        let tmuxPane = userInfo["tmuxPane"] as? String
        let fallbackTarget: FocusTarget? =
            (bundleId != nil || itermSessionId != nil || tmuxPane != nil)
            ? FocusTarget(bundleId: bundleId, itermSessionId: itermSessionId, tmuxPane: tmuxPane)
            : nil

        Task { @MainActor [weak self] in
            self?.onClickNotification(eventId, fallbackTarget)
        }
        completionHandler()
    }
}
