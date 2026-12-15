import AppKit
import SwiftUI

final class NonActivatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class FloatingPillWindowController: NSObject, NSWindowDelegate {
    private static let posXKey = "AgentStatus.PillOriginX"
    private static let posYKey = "AgentStatus.PillOriginY"

    let panel: NonActivatingPanel
    private let hostingView: NSHostingView<PillView>

    init(rootView: PillView) {
        let hostingView = NSHostingView(rootView: rootView)
        let fitting = hostingView.fittingSize
        let size = NSSize(
            width: max(44, ceil(fitting.width)),
            height: max(44, ceil(fitting.height))
        )
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor

        let panel = NonActivatingPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.contentView = hostingView
        panel.setContentSize(size)

        self.panel = panel
        self.hostingView = hostingView
        super.init()
        panel.delegate = self

        restoreOrDefaultPosition()
    }

    func resizeToFitContent() {
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        let newSize = NSSize(
            width: max(44, ceil(fitting.width)),
            height: max(44, ceil(fitting.height))
        )
        let oldFrame = panel.frame
        let centerX = oldFrame.midX
        let centerY = oldFrame.midY
        var newOrigin = NSPoint(x: centerX - newSize.width / 2.0, y: centerY - newSize.height / 2.0)

        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(oldFrame) }) ?? NSScreen.main {
            newOrigin = clamp(origin: newOrigin, size: newSize, within: screen.visibleFrame)
        }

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
                let clamped = clamp(origin: candidate.origin, size: size, within: matchingScreen.visibleFrame)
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
        panel.setFrameOrigin(clamp(origin: NSPoint(x: x, y: y), size: size, within: visible))
    }

    private func clamp(origin: NSPoint, size: NSSize, within visible: NSRect) -> NSPoint {
        let minX = visible.minX + 8
        let maxX = max(minX, visible.maxX - size.width - 8)
        let minY = visible.minY + 8
        let maxY = max(minY, visible.maxY - size.height - 8)
        return NSPoint(
            x: min(max(origin.x, minX), maxX),
            y: min(max(origin.y, minY), maxY)
        )
    }
}
