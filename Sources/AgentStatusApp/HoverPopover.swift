import AgentStatusCore
import AppKit
import SwiftUI

/// Coordinates hover transitions between individual LEDs, the pill housing (working card),
/// and the open hover popover so moving from a lit LED to its popover is not hijacked by the
/// working card.
@MainActor
final class HoverPopoverCoordinator {
    enum VisibleCard: Equatable {
        case light(LightStatus)
        case working
    }

    private(set) var visibleCard: VisibleCard?
    private var hoveredLight: LightStatus?
    private var isHoveringHousing = false
    private var isPointerInCard = false
    private var hideWorkItem: DispatchWorkItem?
    private var workingSwitchWorkItem: DispatchWorkItem?

    private let hideDelay: TimeInterval
    private let workingSwitchDelay: TimeInterval
    private let hasWorkingSessions: () -> Bool
    private let onShowLight: (LightStatus, Int) -> Void
    private let onShowWorking: () -> Void
    private let onHide: () -> Void
    private let scheduleAfter: (TimeInterval, DispatchWorkItem) -> Void

    init(
        hideDelay: TimeInterval = 0.18,
        workingSwitchDelay: TimeInterval = 0.25,
        hasWorkingSessions: @escaping () -> Bool,
        onShowLight: @escaping (LightStatus, Int) -> Void,
        onShowWorking: @escaping () -> Void,
        onHide: @escaping () -> Void,
        scheduleAfter: @escaping (TimeInterval, DispatchWorkItem) -> Void = { delay, item in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    ) {
        self.hideDelay = hideDelay
        self.workingSwitchDelay = workingSwitchDelay
        self.hasWorkingSessions = hasWorkingSessions
        self.onShowLight = onShowLight
        self.onShowWorking = onShowWorking
        self.onHide = onHide
        self.scheduleAfter = scheduleAfter
    }

    func hoverLight(_ status: LightStatus, index: Int, hovering: Bool) {
        if hovering {
            hoveredLight = status
            cancelPendingTimers()
            visibleCard = .light(status)
            onShowLight(status, index)
        } else {
            if hoveredLight == status {
                hoveredLight = nil
            }
            if hoveredLight == nil {
                if isHoveringHousing, hasWorkingSessions() {
                    scheduleWorkingSwitch()
                } else {
                    scheduleHide()
                }
            }
        }
    }

    func hoverHousing(_ hovering: Bool) {
        isHoveringHousing = hovering
        if hovering {
            if hoveredLight == nil, hasWorkingSessions() {
                if case .light = visibleCard {
                    scheduleWorkingSwitch()
                } else {
                    cancelPendingTimers()
                    visibleCard = .working
                    onShowWorking()
                }
            }
        } else {
            workingSwitchWorkItem?.cancel()
            workingSwitchWorkItem = nil
            if hoveredLight == nil {
                scheduleHide()
            }
        }
    }

    func hoverCard(_ hovering: Bool) {
        isPointerInCard = hovering
        if hovering {
            cancelPendingTimers()
        } else {
            scheduleHide()
        }
    }

    func workingSessionsDidChange() {
        guard visibleCard == .working else { return }
        if hasWorkingSessions() {
            onShowWorking()
        } else {
            dismissImmediately()
        }
    }

    func dismissImmediately() {
        cancelPendingTimers()
        isPointerInCard = false
        visibleCard = nil
        onHide()
    }

    private func cancelPendingTimers() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        workingSwitchWorkItem?.cancel()
        workingSwitchWorkItem = nil
    }

    private func scheduleHide() {
        hideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hideWorkItem = nil
            guard !self.isPointerInCard else { return }
            self.dismissImmediately()
        }
        hideWorkItem = item
        scheduleAfter(hideDelay, item)
    }

    private func scheduleWorkingSwitch() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        workingSwitchWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.workingSwitchWorkItem = nil
            guard !self.isPointerInCard, self.hoveredLight == nil, self.isHoveringHousing else { return }
            if self.hasWorkingSessions() {
                self.visibleCard = .working
                self.onShowWorking()
            } else {
                self.dismissImmediately()
            }
        }
        workingSwitchWorkItem = item
        scheduleAfter(workingSwitchDelay, item)
    }
}

@MainActor
final class HoverPopoverController {
    private var panel: NSPanel?

    private let onSelectEvent: (StatusEvent) -> Void
    private let onSelectWorkingSession: (WorkingSession) -> Void
    private let onDismissWorkingSession: (WorkingSession) -> Void
    private let onHoverCardChanged: (Bool) -> Void

    init(
        onSelectEvent: @escaping (StatusEvent) -> Void,
        onSelectWorkingSession: @escaping (WorkingSession) -> Void,
        onDismissWorkingSession: @escaping (WorkingSession) -> Void,
        onHoverCardChanged: @escaping (Bool) -> Void
    ) {
        self.onSelectEvent = onSelectEvent
        self.onSelectWorkingSession = onSelectWorkingSession
        self.onDismissWorkingSession = onDismissWorkingSession
        self.onHoverCardChanged = onHoverCardChanged
    }

    func show(
        for status: LightStatus,
        events: [StatusEvent],
        relativeTo pillFrame: NSRect,
        format: WidgetFormat,
        lightIndex: Int,
        theme: WidgetTheme
    ) {
        let contentView = HoverCardView(
            status: status,
            events: events,
            theme: theme,
            onSelectEvent: { [weak self] event in
                self?.onSelectEvent(event)
            },
            onHoverCard: { [weak self] in self?.onHoverCardChanged($0) }
        )

        present(contentView, minSize: NSSize(width: 200, height: 44), near: pillFrame) {
            width, height, screenFrame in
            let gap: CGFloat = 6
            if format == .horizontal {
                // Place above or below the horizontal pill, aligned over the hovered LED
                let stepWidth = pillFrame.width / 4.0
                let ledMidX = pillFrame.minX + (CGFloat(lightIndex) + 0.5) * stepWidth
                let placeBelow = pillFrame.midY > screenFrame.midY
                return NSPoint(
                    x: ledMidX - width / 2.0,
                    y: placeBelow ? (pillFrame.minY - height - gap) : (pillFrame.maxY + gap)
                )
            }
            // Place beside the vertical/grid/star widget (left side if on right half of screen, else right)
            let placeOnLeft = pillFrame.midX > screenFrame.midX
            let x = placeOnLeft ? (pillFrame.minX - width - gap) : (pillFrame.maxX + gap)
            if format == .vertical {
                let stepHeight = pillFrame.height / 4.0
                let ledMidY = pillFrame.maxY - (CGFloat(lightIndex) + 0.5) * stepHeight
                return NSPoint(x: x, y: ledMidY - height / 2.0)
            }
            return NSPoint(x: x, y: pillFrame.midY - height / 2.0)
        }
    }

    func showWorking(
        sessions: [WorkingSession],
        relativeTo pillFrame: NSRect,
        format: WidgetFormat,
        theme: WidgetTheme
    ) {
        guard !sessions.isEmpty else {
            hide()
            return
        }

        let contentView = WorkingHoverCardView(
            sessions: sessions,
            theme: theme,
            onSelectSession: { [weak self] session in
                self?.onSelectWorkingSession(session)
            },
            onDismissSession: { [weak self] session in
                self?.onDismissWorkingSession(session)
            },
            onHoverCard: { [weak self] in self?.onHoverCardChanged($0) }
        )

        present(contentView, minSize: NSSize(width: 210, height: 52), near: pillFrame) {
            width, height, screenFrame in
            let gap: CGFloat = 6
            if format == .horizontal {
                let placeBelow = pillFrame.midY > screenFrame.midY
                return NSPoint(
                    x: pillFrame.minX,
                    y: placeBelow ? (pillFrame.minY - height - gap) : (pillFrame.maxY + gap)
                )
            }
            let placeOnLeft = pillFrame.midX > screenFrame.midX
            let x = placeOnLeft ? (pillFrame.minX - width - gap) : (pillFrame.maxX + gap)
            let y = format == .star ? pillFrame.midY - height / 2.0 : pillFrame.maxY - height - 6
            return NSPoint(x: x, y: y)
        }
    }

    /// Measures `view`, then places the card at `origin(width, height, screenVisibleFrame)`,
    /// clamped inside the visible frame of the screen showing the widget.
    private func present<Content: View>(
        _ view: Content,
        minSize: NSSize,
        near pillFrame: NSRect,
        origin: (CGFloat, CGFloat, NSRect) -> NSPoint
    ) {
        let hosting = NSHostingController(rootView: view)
        hosting.view.layoutSubtreeIfNeeded()
        let fittingSize = hosting.view.fittingSize
        let size = NSSize(
            width: max(minSize.width, min(300, fittingSize.width)),
            height: max(minSize.height, fittingSize.height)
        )

        let panel = ensurePanel()
        panel.contentViewController = hosting

        let screenFrame = NSScreen.visibleFrame(for: pillFrame)
        let clamped = clampOrigin(origin(size.width, size.height, screenFrame), size: size, within: screenFrame)
        panel.setFrame(NSRect(origin: clamped, size: size), display: true)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> NSPanel {
        if let panel {
            return panel
        }
        let panel = NonActivatingPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60), hasShadow: true)
        self.panel = panel
        return panel
    }
}

extension View {
    /// Rounded translucent card background shared by the hover cards.
    func hoverCardChrome(isLight: Bool) -> some View {
        background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(
                    isLight
                        ? Color(nsColor: NSColor(calibratedWhite: 0.97, alpha: 0.96))
                        : Color(nsColor: NSColor(calibratedWhite: 0.10, alpha: 0.94))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .stroke(isLight ? Color.black.opacity(0.14) : Color.white.opacity(0.15), lineWidth: 1)
                )
        )
    }
}

/// Tinted capsule with the agent name.
private struct AgentBadge: View {
    let agent: String
    let tint: Color
    let isLight: Bool

    var body: some View {
        Text(agent)
            .font(.system(size: 11.5, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(isLight ? 0.16 : 0.22))
            .foregroundStyle(tint)
            .clipShape(Capsule())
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
                                    AgentBadge(agent: event.agent, tint: badgeTint, isLight: isLight)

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
        .hoverCardChrome(isLight: isLight)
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
    private var badgeTint: Color { isLight ? Self.lightWorkingOrange : Color.workingOrange }
    private var dividerColor: Color { isLight ? Color.black.opacity(0.10) : Color.white.opacity(0.14) }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(Color.workingOrange)
                        .frame(width: 9, height: 9)
                        .shadow(color: Color.workingOrange.opacity(0.85), radius: 3)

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
                                        AgentBadge(agent: session.agent, tint: badgeTint, isLight: isLight)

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
            .hoverCardChrome(isLight: isLight)
            .onHover { hovering in
                onHoverCard(hovering)
            }
        }
    }
}
