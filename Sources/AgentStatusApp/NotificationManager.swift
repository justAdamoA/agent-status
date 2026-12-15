import AgentStatusCore
import AppKit
import CoreGraphics
import Foundation
import UserNotifications

@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    private let onClickNotification: (String?, FocusTarget?) -> Void
    private var isAvailable = false
    private var badgePNGCache: [LightStatus: Data] = [:]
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
        content.title = "\(event.status.label) — \(event.agent) · \(event.project)"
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

        if let attachment = makeAttachment(for: event.status) {
            content.attachments = [attachment]
        }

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

    // MARK: - Per-Status Badge Attachments

    private func makeAttachment(for status: LightStatus) -> UNNotificationAttachment? {
        guard let pngData = badgePNG(for: status) else { return nil }
        // UNNotificationAttachment moves the file into its own store, so write a fresh temp copy each time
        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-status-\(status.rawValue)-\(UUID().uuidString).png")
        do {
            try pngData.write(to: tmpURL)
            return try UNNotificationAttachment(identifier: status.rawValue, url: tmpURL, options: nil)
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
            return nil
        }
    }

    private func badgePNG(for status: LightStatus) -> Data? {
        if let cached = badgePNGCache[status] {
            return cached
        }
        guard let rendered = Self.renderStatusBadgePNG(for: status) else { return nil }
        badgePNGCache[status] = rendered
        return rendered
    }

    private static func renderStatusBadgePNG(for status: LightStatus) -> Data? {
        let pixels = 192
        let size = CGFloat(pixels)
        let image = NSImage(size: NSSize(width: size, height: size))

        let rgb: (r: CGFloat, g: CGFloat, b: CGFloat)
        let symbolName: String
        switch status {
        case .done:
            rgb = (0.20, 0.85, 0.52)
            symbolName = "checkmark"
        case .failed:
            rgb = (0.96, 0.32, 0.34)
            symbolName = "xmark"
        case .question:
            rgb = (0.28, 0.62, 1.00)
            symbolName = "questionmark"
        case .approval:
            rgb = (0.99, 0.78, 0.20)
            symbolName = "exclamationmark"
        }

        image.lockFocus()
        guard let ctx = NSGraphicsContext.current?.cgContext else {
            image.unlockFocus()
            return nil
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()

        // Dark rounded-square backdrop
        let tileRect = CGRect(x: 0, y: 0, width: size, height: size)
        let tilePath = CGPath(
            roundedRect: tileRect, cornerWidth: size * 0.22, cornerHeight: size * 0.22, transform: nil)
        ctx.addPath(tilePath)
        ctx.setFillColor(CGColor(red: 0.10, green: 0.11, blue: 0.14, alpha: 1.0))
        ctx.fillPath()

        // Soft colored ambient glow
        let cx = size / 2
        let cy = size / 2
        let haloColors =
            [
                CGColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 0.55),
                CGColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 0.0),
            ] as CFArray
        if let halo = CGGradient(colorsSpace: colorSpace, colors: haloColors, locations: [0.25, 1.0]) {
            ctx.drawRadialGradient(
                halo,
                startCenter: CGPoint(x: cx, y: cy),
                startRadius: 0,
                endCenter: CGPoint(x: cx, y: cy),
                endRadius: size * 0.48,
                options: []
            )
        }

        // Glowing colored circle
        let orbDiameter = size * 0.64
        let orbRect = CGRect(
            x: (size - orbDiameter) / 2, y: (size - orbDiameter) / 2, width: orbDiameter, height: orbDiameter)
        ctx.saveGState()
        ctx.addEllipse(in: orbRect)
        ctx.clip()
        let orbColors =
            [
                CGColor(red: min(1, rgb.r + 0.28), green: min(1, rgb.g + 0.28), blue: min(1, rgb.b + 0.28), alpha: 1.0),
                CGColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0),
                CGColor(red: rgb.r * 0.78, green: rgb.g * 0.78, blue: rgb.b * 0.78, alpha: 1.0),
            ] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: orbColors, locations: [0.0, 0.5, 1.0]) {
            ctx.drawRadialGradient(
                grad,
                startCenter: CGPoint(x: cx - orbDiameter * 0.18, y: cy + orbDiameter * 0.18),
                startRadius: orbDiameter * 0.05,
                endCenter: CGPoint(x: cx, y: cy),
                endRadius: orbDiameter * 0.55,
                options: [.drawsAfterEndLocation]
            )
        }
        ctx.restoreGState()

        // Crisp white SF Symbol centered in the orb
        let config = NSImage.SymbolConfiguration(pointSize: size * 0.30, weight: .bold)
        if let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        {
            let tinted = NSImage(size: sym.size, flipped: false) { rect in
                sym.draw(in: rect)
                NSColor.white.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            let symRect = NSRect(
                x: (size - tinted.size.width) / 2,
                y: (size - tinted.size.height) / 2,
                width: tinted.size.width,
                height: tinted.size.height
            )
            tinted.draw(in: symRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        }

        image.unlockFocus()

        guard let tiff = image.tiffRepresentation,
            let rep = NSBitmapImageRep(data: tiff)
        else {
            return nil
        }
        return rep.representation(using: .png, properties: [:])
    }
}
