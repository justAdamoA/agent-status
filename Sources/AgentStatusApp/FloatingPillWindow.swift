import AppKit
import SwiftUI

extension NSScreen {
    /// Visible frame of the screen showing `rect` (by center, then any overlap), else the main screen.
    static func visibleFrame(for rect: NSRect) -> NSRect {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let screen =
            screens.first(where: { $0.frame.contains(center) })
            ?? screens.first(where: { $0.frame.intersects(rect) })
            ?? main
        return screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

/// Clamps a window origin so a window of `size` stays 8pt inside `visible`.
func clampOrigin(_ origin: NSPoint, size: NSSize, within visible: NSRect) -> NSPoint {
    let minX = visible.minX + 8
    let maxX = max(minX, visible.maxX - size.width - 8)
    let minY = visible.minY + 8
    let maxY = max(minY, visible.maxY - size.height - 8)
    return NSPoint(
        x: min(max(origin.x, minX), maxX),
        y: min(max(origin.y, minY), maxY)
    )
}

final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    var onDragBegan: (() -> Void)?
    var onDragEnded: (() -> Void)?
    /// Right-click / Control-click handler; when set, those clicks never reach the content view.
    var onContextMenu: ((NSEvent) -> Void)?

    /// Borderless, transparent, non-activating floating panel shown on every Space above full-screen apps.
    convenience init(contentRect: NSRect, hasShadow: Bool) {
        self.init(
            contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        isOpaque = false
        backgroundColor = .clear
        self.hasShadow = hasShadow
        hidesOnDeactivate = false
    }

    private static let dragThreshold: CGFloat = 4.0

    private var isTrackingLeftMouse = false
    private var isDraggingWindow = false
    private var dragStartMouse: NSPoint = .zero
    private var dragStartOrigin: NSPoint = .zero

    override func sendEvent(_ event: NSEvent) {
        if let onContextMenu,
            event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
        {
            onContextMenu(event)
            return
        }

        switch event.type {
        case .leftMouseDown:
            if !event.modifierFlags.contains(.control) {
                isTrackingLeftMouse = true
                isDraggingWindow = false
                dragStartMouse = NSEvent.mouseLocation
                dragStartOrigin = frame.origin
            }
            super.sendEvent(event)

        case .leftMouseDragged:
            guard isTrackingLeftMouse else {
                super.sendEvent(event)
                return
            }
            let currentMouse = NSEvent.mouseLocation
            let dx = currentMouse.x - dragStartMouse.x
            let dy = currentMouse.y - dragStartMouse.y

            if !isDraggingWindow, hypot(dx, dy) >= Self.dragThreshold {
                isDraggingWindow = true
                cancelPendingPress(from: event)
                onDragBegan?()
            }

            if isDraggingWindow {
                setFrameOrigin(NSPoint(x: dragStartOrigin.x + dx, y: dragStartOrigin.y + dy))
            } else {
                super.sendEvent(event)
            }

        case .leftMouseUp:
            guard isTrackingLeftMouse else {
                super.sendEvent(event)
                return
            }
            let wasDragging = isDraggingWindow
            isTrackingLeftMouse = false
            isDraggingWindow = false

            if wasDragging {
                onDragEnded?()
            } else {
                super.sendEvent(event)
            }

        default:
            super.sendEvent(event)
        }
    }

    /// Synthesizes an off-bounds mouse-up so any SwiftUI Button that received
    /// `leftMouseDown` cancels its press cleanly without firing its click action.
    private func cancelPendingPress(from event: NSEvent) {
        guard
            let cancelEvent = NSEvent.mouseEvent(
                with: .leftMouseUp,
                location: NSPoint(x: -10_000, y: -10_000),
                modifierFlags: event.modifierFlags,
                timestamp: event.timestamp,
                windowNumber: windowNumber,
                context: nil,
                eventNumber: event.eventNumber,
                clickCount: 1,
                pressure: 0
            )
        else {
            return
        }
        super.sendEvent(cancelEvent)
    }
}

@MainActor
final class FloatingPillWindowController: NSObject, NSWindowDelegate {
    private static let posXKey = "AgentStatus.PillOriginX"
    private static let posYKey = "AgentStatus.PillOriginY"

    let panel: NonActivatingPanel
    private let hostingView: NSHostingView<PillView>

    init(rootView: PillView) {
        let hostingView = NSHostingView(rootView: rootView)
        let size = Self.measuredSize(of: hostingView)
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor

        // Draw drop shadow in SwiftUI on the housing shape instead of using WindowServer's
        // alpha-traced window shadow, which creates a dark rim that expands/contracts with
        // the pulsing working/base border glow.
        let panel = NonActivatingPanel(contentRect: NSRect(origin: .zero, size: size), hasShadow: false)
        panel.isMovableByWindowBackground = false
        panel.acceptsMouseMovedEvents = true
        panel.contentView = hostingView
        panel.setContentSize(size)

        self.panel = panel
        self.hostingView = hostingView
        super.init()
        panel.delegate = self
        panel.onDragEnded = { [weak self] in
            self?.clampCurrentPositionToScreen()
        }

        restoreOrDefaultPosition()
    }

    var onDragBegan: (() -> Void)? {
        get { panel.onDragBegan }
        set { panel.onDragBegan = newValue }
    }

    /// Shows `menu` (rebuilt by its delegate) on right-click / Control-click of the widget.
    var contextMenu: NSMenu? {
        didSet {
            panel.onContextMenu = contextMenu.map { menu in
                { [weak self] event in
                    guard let self else { return }
                    NSMenu.popUpContextMenu(menu, with: event, for: self.hostingView)
                }
            }
        }
    }

    private static func measuredSize(of view: NSView) -> NSSize {
        view.layoutSubtreeIfNeeded()
        let fitting = view.fittingSize
        return NSSize(width: max(44, ceil(fitting.width)), height: max(44, ceil(fitting.height)))
    }

    func resizeToFitContent() {
        let newSize = Self.measuredSize(of: hostingView)
        let oldFrame = panel.frame
        let newOrigin = clampOrigin(
            NSPoint(x: oldFrame.midX - newSize.width / 2.0, y: oldFrame.midY - newSize.height / 2.0),
            size: newSize,
            within: NSScreen.visibleFrame(for: oldFrame)
        )
        hostingView.frame = NSRect(origin: .zero, size: newSize)
        panel.setFrame(NSRect(origin: newOrigin, size: newSize), display: true, animate: true)
    }

    func show() {
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }

    var isVisible: Bool {
        panel.isVisible
    }

    func resetPosition() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.posXKey)
        defaults.removeObject(forKey: Self.posYKey)
        positionAtDefault()
    }

    func windowDidMove(_ notification: Notification) {
        let origin = panel.frame.origin
        UserDefaults.standard.set(Double(origin.x), forKey: Self.posXKey)
        UserDefaults.standard.set(Double(origin.y), forKey: Self.posYKey)
    }

    private func restoreOrDefaultPosition() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.posXKey) != nil,
            defaults.object(forKey: Self.posYKey) != nil
        {
            let x = CGFloat(defaults.double(forKey: Self.posXKey))
            let y = CGFloat(defaults.double(forKey: Self.posYKey))
            let size = panel.frame.size
            let candidate = NSRect(origin: NSPoint(x: x, y: y), size: size)
            if let matchingScreen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(candidate) }) {
                let clamped = clampOrigin(candidate.origin, size: size, within: matchingScreen.visibleFrame)
                panel.setFrameOrigin(clamped)
                return
            }
        }
        positionAtDefault()
    }

    private func positionAtDefault() {
        let mouse = NSEvent.mouseLocation
        let screen =
            NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let size = panel.frame.size
        let x = visible.maxX - size.width - 24
        let y = visible.midY - size.height / 2.0
        panel.setFrameOrigin(clampOrigin(NSPoint(x: x, y: y), size: size, within: visible))
    }

    private func clampCurrentPositionToScreen() {
        let frame = panel.frame
        let clamped = clampOrigin(frame.origin, size: frame.size, within: NSScreen.visibleFrame(for: frame))
        if clamped != frame.origin {
            panel.setFrameOrigin(clamped)
        }
    }
}
