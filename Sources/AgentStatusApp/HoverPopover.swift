import AgentStatusCore
import AppKit
import SwiftUI

@MainActor
final class HoverPopoverController {
    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?
    private var isPointerInCard = false
    private var currentStatus: LightStatus?
    private(set) var isShowingWorking = false

    private let onSelectEvent: (StatusEvent) -> Void
    private let onSelectWorkingSession: (WorkingSession) -> Void
    private let onDismissWorkingSession: (WorkingSession) -> Void

    init(
        onSelectEvent: @escaping (StatusEvent) -> Void,
        onSelectWorkingSession: @escaping (WorkingSession) -> Void,
        onDismissWorkingSession: @escaping (WorkingSession) -> Void = { _ in }
    ) {
        self.onSelectEvent = onSelectEvent
        self.onSelectWorkingSession = onSelectWorkingSession
        self.onDismissWorkingSession = onDismissWorkingSession
    }

    func show(
        for status: LightStatus,
        events: [StatusEvent],
        relativeTo pillFrame: NSRect,
        format: WidgetFormat,
        lightIndex: Int,
        theme: WidgetTheme
    ) {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        currentStatus = status
        isShowingWorking = false

        let contentView = HoverCardView(
            status: status,
            events: events,
            theme: theme,
            onSelectEvent: { [weak self] event in
                self?.hideImmediately()
                self?.onSelectEvent(event)
            },
            onHoverCard: { [weak self] hovering in
                self?.isPointerInCard = hovering
                if !hovering {
                    self?.scheduleHide()
                } else {
                    self?.hideWorkItem?.cancel()
                    self?.hideWorkItem = nil
                }
            }
        )

        let hosting = NSHostingController(rootView: contentView)
        hosting.view.layoutSubtreeIfNeeded()
        let fittingSize = hosting.view.fittingSize
        let width = max(200, min(300, fittingSize.width))
        let height = max(44, fittingSize.height)

        let panel = ensurePanel()
        panel.contentViewController = hosting

        let screenFrame =
            NSScreen.screens.first(where: { $0.frame.intersects(pillFrame) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let gap: CGFloat = 10
        var originX: CGFloat
        var originY: CGFloat

        if format == .horizontal {
            // Place above or below the horizontal pill, aligned over the hovered LED
            let stepWidth = pillFrame.width / 4.0
            let ledMidX = pillFrame.minX + (CGFloat(lightIndex) + 0.5) * stepWidth
            originX = ledMidX - width / 2.0
            let placeBelow = pillFrame.midY > screenFrame.midY
            originY = placeBelow ? (pillFrame.minY - height - gap) : (pillFrame.maxY + gap)
        } else {
            // Place beside the vertical/grid/star widget (left side if on right half of screen, else right)
            let placeOnLeft = pillFrame.midX > screenFrame.midX
            originX = placeOnLeft ? (pillFrame.minX - width - gap) : (pillFrame.maxX + gap)

            if format == .vertical {
                let stepHeight = pillFrame.height / 4.0
                let ledMidY = pillFrame.maxY - (CGFloat(lightIndex) + 0.5) * stepHeight
                originY = ledMidY - height / 2.0
            } else {
                originY = pillFrame.midY - height / 2.0
            }
        }

        originX = max(screenFrame.minX + 8, min(originX, screenFrame.maxX - width - 8))
        originY = max(screenFrame.minY + 8, min(originY, screenFrame.maxY - height - 8))

        panel.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)
        panel.orderFrontRegardless()
    }

    func showWorking(
        sessions: [WorkingSession],
        relativeTo pillFrame: NSRect,
        format: WidgetFormat,
        theme: WidgetTheme
    ) {
        guard !sessions.isEmpty else {
            hideImmediately()
            return
        }

        hideWorkItem?.cancel()
        hideWorkItem = nil
        currentStatus = nil
        isShowingWorking = true

        let contentView = WorkingHoverCardView(
            sessions: sessions,
            theme: theme,
            onSelectSession: { [weak self] session in
                self?.hideImmediately()
                self?.onSelectWorkingSession(session)
            },
            onDismissSession: { [weak self] session in
                self?.hideImmediately()
                self?.onDismissWorkingSession(session)
            },
            onHoverCard: { [weak self] hovering in
                self?.isPointerInCard = hovering
                if !hovering {
                    self?.scheduleHide()
                } else {
                    self?.hideWorkItem?.cancel()
                    self?.hideWorkItem = nil
                }
            }
        )

        let hosting = NSHostingController(rootView: contentView)
        hosting.view.layoutSubtreeIfNeeded()
        let fittingSize = hosting.view.fittingSize
        let width = max(210, min(300, fittingSize.width))
        let height = max(52, fittingSize.height)

        let panel = ensurePanel()
        panel.contentViewController = hosting

        let screenFrame =
            NSScreen.screens.first(where: { $0.frame.intersects(pillFrame) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let gap: CGFloat = 10
        var originX: CGFloat
        var originY: CGFloat

        if format == .horizontal {
            originX = pillFrame.minX
            let placeBelow = pillFrame.midY > screenFrame.midY
            originY = placeBelow ? (pillFrame.minY - height - gap) : (pillFrame.maxY + gap)
        } else {
            let placeOnLeft = pillFrame.midX > screenFrame.midX
            originX = placeOnLeft ? (pillFrame.minX - width - gap) : (pillFrame.maxX + gap)
            if format == .star {
                originY = pillFrame.midY - height / 2.0
            } else {
                originY = pillFrame.maxY - height - 6
            }
        }

        originX = max(screenFrame.minX + 8, min(originX, screenFrame.maxX - width - 8))
        originY = max(screenFrame.minY + 8, min(originY, screenFrame.maxY - height - 8))

        panel.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)
        panel.orderFrontRegardless()
    }

    func scheduleHide() {
        hideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isPointerInCard else { return }
            self.hideImmediately()
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: item)
    }

    func hideImmediately() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        isPointerInCard = false
        currentStatus = nil
        isShowingWorking = false
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel {
            return existing
        }
        let p = NonActivatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 60),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isFloatingPanel = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.hidesOnDeactivate = false
        self.panel = p
        return p
    }
}

struct HoverCardView: View {
    @Environment(\.colorScheme) private var colorScheme

    let status: LightStatus
    let events: [StatusEvent]
    let theme: WidgetTheme
    let onSelectEvent: (StatusEvent) -> Void
    let onHoverCard: (Bool) -> Void

    private var isLight: Bool { theme.isLight(for: colorScheme) }
    private var primaryText: Color { isLight ? Color.black.opacity(0.88) : .white }
    private var secondaryText: Color { isLight ? Color.black.opacity(0.68) : Color.white.opacity(0.88) }
    private var detailText: Color { isLight ? Color.black.opacity(0.58) : Color.white.opacity(0.70) }
    private var mutedText: Color { isLight ? Color.black.opacity(0.45) : Color.white.opacity(0.52) }
    private var badgeTint: Color { isLight ? status.lightThemeAccent : status.swiftUIColor }
    private var cardFill: Color {
        isLight
            ? Color(nsColor: NSColor(calibratedWhite: 0.97, alpha: 0.96))
            : Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 0.94))
    }
    private var cardBorder: Color { isLight ? Color.black.opacity(0.14) : Color.white.opacity(0.15) }
    private var dividerColor: Color { isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.14) }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Circle()
                    .fill(status.swiftUIColor)
                    .frame(width: 9, height: 9)
                    .shadow(color: events.isEmpty ? .clear : status.swiftUIColor.opacity(0.8), radius: 3)

                Text(status.label)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(primaryText)

                Spacer(minLength: 10)

                if events.isEmpty {
                    Text("Idle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(mutedText)
                } else {
                    Text("Click to focus")
                        .font(.system(size: 11.5))
                        .foregroundStyle(mutedText)
                }
            }

            if !events.isEmpty {
                Divider()
                    .background(dividerColor)

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(events) { event in
                        Button {
                            onSelectEvent(event)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(event.agent)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(badgeTint.opacity(isLight ? 0.16 : 0.22))
                                        .foregroundStyle(badgeTint)
                                        .clipShape(Capsule())

                                    Text(event.project)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(primaryText)
                                        .lineLimit(1)

                                    Spacer(minLength: 6)

                                    Text(relativeTime(event.timestamp))
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(mutedText)
                                }

                                if let subtitle = event.subtitle, !subtitle.isEmpty {
                                    Text(subtitle)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(secondaryText)
                                        .lineLimit(1)
                                }

                                if let detail = event.detail, !detail.isEmpty {
                                    Text(detail)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(detailText)
                                        .lineLimit(2)
                                }
                            }
                            .padding(.vertical, 3)
                            .padding(.horizontal, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(minWidth: 200, maxWidth: 300, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(cardFill)
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(cardBorder, lineWidth: 1)
                )
        )
        .onHover { hovering in
            onHoverCard(hovering)
        }
    }

    private func relativeTime(_ date: Date) -> String {
        let seconds = Int(max(0, Date().timeIntervalSince(date)))
        if seconds < 5 { return "now" }
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        return "\(minutes / 60)h"
    }
}

struct WorkingHoverCardView: View {
    private static let workingOrange = Color(red: 1.0, green: 0.56, blue: 0.14)
    private static let lightWorkingOrange = Color(red: 0.78, green: 0.36, blue: 0.0)

    @Environment(\.colorScheme) private var colorScheme

    let sessions: [WorkingSession]
    let theme: WidgetTheme
    let onSelectSession: (WorkingSession) -> Void
    let onDismissSession: (WorkingSession) -> Void
    let onHoverCard: (Bool) -> Void

    private var isLight: Bool { theme.isLight(for: colorScheme) }
    private var primaryText: Color { isLight ? Color.black.opacity(0.88) : .white }
    private var secondaryText: Color { isLight ? Color.black.opacity(0.62) : Color.white.opacity(0.72) }
    private var mutedText: Color { isLight ? Color.black.opacity(0.45) : Color.white.opacity(0.55) }
    private var badgeTint: Color { isLight ? Self.lightWorkingOrange : Self.workingOrange }
    private var cardFill: Color {
        isLight
            ? Color(nsColor: NSColor(calibratedWhite: 0.97, alpha: 0.96))
            : Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 0.94))
    }
    private var cardBorder: Color { isLight ? Color.black.opacity(0.14) : Color.white.opacity(0.15) }
    private var dividerColor: Color { isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.14) }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(Self.workingOrange)
                        .frame(width: 9, height: 9)
                        .shadow(color: Self.workingOrange.opacity(0.85), radius: 3)

                    Text("Working")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(primaryText)

                    Spacer(minLength: 10)

                    Text("\(sessions.count) active")
                        .font(.system(size: 11.5))
                        .foregroundStyle(mutedText)
                }

                Divider()
                    .background(dividerColor)

                VStack(alignment: .leading, spacing: 7) {
                    ForEach(sessions) { session in
                        HStack(alignment: .center, spacing: 6) {
                            Button {
                                onSelectSession(session)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(session.agent)
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(badgeTint.opacity(isLight ? 0.16 : 0.22))
                                            .foregroundStyle(badgeTint)
                                            .clipShape(Capsule())

                                        Text(session.project)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(primaryText)
                                            .lineLimit(1)

                                        Spacer(minLength: 4)
                                    }

                                    HStack(spacing: 4) {
                                        Text("Working for")
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(secondaryText)

                                        Text(session.formattedDuration(now: context.date))
                                            .font(.system(size: 14, weight: .bold).monospacedDigit())
                                            .foregroundStyle(primaryText)
                                    }
                                    .lineLimit(1)
                                }
                                .padding(.vertical, 3)
                                .padding(.horizontal, 4)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                onDismissSession(session)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(secondaryText)
                                    .frame(width: 24, height: 24)
                                    .background(
                                        Circle()
                                            .fill(isLight ? Color.black.opacity(0.07) : Color.white.opacity(0.09))
                                    )
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .help("Dismiss working session")
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(minWidth: 210, maxWidth: 300, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(cardFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(cardBorder, lineWidth: 1)
                    )
            )
            .onHover { hovering in
                onHoverCard(hovering)
            }
        }
    }
}
