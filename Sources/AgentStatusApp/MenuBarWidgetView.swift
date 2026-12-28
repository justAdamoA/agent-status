import AgentStatusCore
import AppKit
import SwiftUI

enum MenuBarWidgetLayout {
    static let imageSize = NSSize(width: 148, height: 22)

    static func formatCount(_ count: Int) -> String {
        count > 9 ? "9+" : "\(count)"
    }

    static func symbolName(for status: LightStatus, lit: Bool) -> String {
        let base: String =
            switch status {
            case .done: "checkmark.circle"
            case .failed: "xmark.circle"
            case .question: "questionmark.circle"
            case .approval: "hand.raised.circle"
            }
        return lit ? "\(base).fill" : base
    }

    static func status(atX x: CGFloat, width: CGFloat) -> LightStatus? {
        guard width > 0, x >= 0, x < width else { return nil }
        let cases = LightStatus.allCases
        let idx = min(Int((x / width) * CGFloat(cases.count)), cases.count - 1)
        return cases[idx]
    }

    /// Resolves the menu bar item's frame on whichever screen the pointer is hovering,
    /// accounting for macOS mirroring `NSStatusBarButton.image` at the same right-edge offset on secondary displays.
    static func hitFrame(
        at point: NSPoint,
        buttonFrame: NSRect,
        screenFrames: [(frame: NSRect, visibleFrame: NSRect)]
    ) -> NSRect? {
        if buttonFrame.contains(point) {
            return buttonFrame
        }
        guard
            let target = screenFrames.first(where: { $0.frame.contains(point) }),
            point.y >= target.visibleFrame.maxY,
            let source = screenFrames.first(where: { $0.frame.intersects(buttonFrame) })
        else {
            return nil
        }
        let rightOffset = source.frame.maxX - buttonFrame.maxX
        let mirrored = NSRect(
            x: target.frame.maxX - rightOffset - buttonFrame.width,
            y: target.frame.maxY - buttonFrame.height,
            width: buttonFrame.width,
            height: buttonFrame.height
        )
        return mirrored.contains(point) ? mirrored : nil
    }
}

enum MenuBarWidgetRenderer {
    private static let workingOrange = NSColor(calibratedRed: 1.0, green: 0.56, blue: 0.14, alpha: 1.0)

    static func needsAnimation(
        isWorking: Bool,
        workingBorderStyle: BorderStyle,
        baseBorderStyle: BorderStyle
    ) -> Bool {
        let showWorking = isWorking && workingBorderStyle != .off
        if showWorking {
            return workingBorderStyle == .pulsing
        }
        return baseBorderStyle == .pulsing
    }

    /// Renders the expanded 4-counter menu bar widget into an `NSImage` so macOS mirrors it across all displays.
    static func makeImage(
        counts: [LightStatus: Int],
        isWorking: Bool,
        workingBorderStyle: BorderStyle,
        baseBorderStyle: BorderStyle,
        baseBorderIntensity: BaseBorderIntensity,
        baseBorderColor: BaseBorderColor,
        phase: Double,
        rainbowPhase: Double
    ) -> NSImage {
        let size = MenuBarWidgetLayout.imageSize
        let image = NSImage(size: size, flipped: false) { _ in
            let capsuleRect = NSRect(x: 1.5, y: 1.0, width: size.width - 3.0, height: size.height - 2.0)
            let radius = capsuleRect.height / 2.0
            let capsulePath = NSBezierPath(roundedRect: capsuleRect, xRadius: radius, yRadius: radius)

            NSColor.labelColor.withAlphaComponent(0.08).setFill()
            capsulePath.fill()

            drawBorder(
                capsuleRect: capsuleRect,
                capsulePath: capsulePath,
                radius: radius,
                isWorking: isWorking,
                workingBorderStyle: workingBorderStyle,
                baseBorderStyle: baseBorderStyle,
                baseBorderIntensity: baseBorderIntensity,
                baseBorderColor: baseBorderColor,
                phase: phase,
                rainbowPhase: rainbowPhase
            )

            let insetX: CGFloat = 8.0
            let cases = LightStatus.allCases
            let slotWidth = (size.width - insetX * 2.0) / CGFloat(cases.count)
            let iconBox: CGFloat = 14.0

            for (index, status) in cases.enumerated() {
                let count = counts[status, default: 0]
                let isLit = count > 0
                let slotMinX = insetX + CGFloat(index) * slotWidth
                let iconRect = NSRect(
                    x: slotMinX + 1.0,
                    y: (size.height - iconBox) / 2.0,
                    width: iconBox,
                    height: iconBox
                )

                let symbolColors: [NSColor]
                if isLit {
                    let glyphColor: NSColor =
                        switch status {
                        case .done, .approval: NSColor.black.withAlphaComponent(0.84)
                        case .failed, .question: .white
                        }
                    symbolColors = [glyphColor, status.nsColor]
                } else {
                    symbolColors = [NSColor.labelColor.withAlphaComponent(0.28)]
                }

                drawSymbol(
                    MenuBarWidgetLayout.symbolName(for: status, lit: isLit),
                    in: iconRect,
                    colors: symbolColors,
                    pointSize: isLit ? 13.0 : 12.5,
                    weight: isLit ? .semibold : .regular
                )

                let label = MenuBarWidgetLayout.formatCount(count) as NSString
                let font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: isLit ? .semibold : .regular)
                let color = NSColor.labelColor.withAlphaComponent(isLit ? 0.96 : 0.36)
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
                let textSize = label.size(withAttributes: attrs)
                let textOrigin = NSPoint(
                    x: iconRect.maxX + 3.0,
                    y: (size.height - textSize.height) / 2.0 + 0.5
                )
                label.draw(at: textOrigin, withAttributes: attrs)
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func drawSymbol(
        _ name: String,
        in rect: NSRect,
        colors: [NSColor],
        pointSize: CGFloat,
        weight: NSFont.Weight
    ) {
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: colors))
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        else { return }
        let s = img.size
        img.draw(
            in: NSRect(x: rect.midX - s.width / 2.0, y: rect.midY - s.height / 2.0, width: s.width, height: s.height))
    }

    private static func drawBorder(
        capsuleRect: NSRect,
        capsulePath: NSBezierPath,
        radius: CGFloat,
        isWorking: Bool,
        workingBorderStyle: BorderStyle,
        baseBorderStyle: BorderStyle,
        baseBorderIntensity: BaseBorderIntensity,
        baseBorderColor: BaseBorderColor,
        phase: Double,
        rainbowPhase: Double
    ) {
        let showWorking = isWorking && workingBorderStyle != .off
        if showWorking {
            workingOrange.withAlphaComponent(0.55 + 0.42 * phase).setStroke()
            capsulePath.lineWidth = 1.6
            capsulePath.stroke()
            return
        }

        if baseBorderStyle != .off {
            let isStrong = baseBorderIntensity == .strong
            let isRainbow = baseBorderColor == .rainbow
            let animateOpacity = baseBorderStyle == .pulsing && !isRainbow
            let rimFactor = animateOpacity ? (0.60 + 0.40 * phase) : 1.0
            let rimOpacity = (isStrong ? 0.94 : 0.62) * rimFactor
            let rimWidth: CGFloat = isStrong ? 1.8 : 1.2

            if isRainbow, let ctx = NSGraphicsContext.current?.cgContext {
                drawRainbowBorder(
                    in: ctx,
                    rect: capsuleRect,
                    radius: radius,
                    lineWidth: rimWidth,
                    opacity: rimOpacity,
                    phase: rainbowPhase
                )
            } else {
                NSColor(baseBorderColor.swiftUIColor).withAlphaComponent(rimOpacity).setStroke()
                capsulePath.lineWidth = rimWidth
                capsulePath.stroke()
            }
            return
        }

        NSColor.labelColor.withAlphaComponent(0.18).setStroke()
        capsulePath.lineWidth = 0.8
        capsulePath.stroke()
    }

    private static func drawRainbowBorder(
        in ctx: CGContext,
        rect: NSRect,
        radius: CGFloat,
        lineWidth: CGFloat,
        opacity: Double,
        phase: Double
    ) {
        let cgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let stroked = cgPath.copy(strokingWithWidth: lineWidth, lineCap: .round, lineJoin: .round, miterLimit: 4)
        let colors = BaseBorderColor.rainbowColors.map { NSColor($0).withAlphaComponent(opacity).cgColor }
        guard
            let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors as CFArray,
                locations: nil
            )
        else { return }

        ctx.saveGState()
        ctx.addPath(stroked)
        ctx.clip()
        // Shift a 2x-wide linear rainbow across the capsule so pulsing smoothly cycles colors.
        let shift = CGFloat(phase.truncatingRemainder(dividingBy: 1.0)) * rect.width
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.minX - shift, y: rect.midY),
            end: CGPoint(x: rect.maxX + rect.width - shift, y: rect.midY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()
    }
}

/// Tracks pointer hover over the expanded `NSStatusItem` across background apps and secondary monitors.
@MainActor
final class MenuBarHoverMonitor {
    private let buttonFrameProvider: () -> NSRect?
    private let onHoverChanged: (Bool, NSRect?) -> Void
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var isHovering = false
    private(set) var lastAnchorFrame: NSRect?

    init(
        buttonFrameProvider: @escaping () -> NSRect?,
        onHoverChanged: @escaping (Bool, NSRect?) -> Void
    ) {
        self.buttonFrameProvider = buttonFrameProvider
        self.onHoverChanged = onHoverChanged
    }

    func start() {
        guard globalMonitor == nil, localMonitor == nil else { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkPointer()
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            self?.checkPointer()
            return event
        }
    }

    func stop() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
        if isHovering {
            isHovering = false
            lastAnchorFrame = nil
            onHoverChanged(false, nil)
        }
    }

    private func checkPointer() {
        guard let buttonFrame = buttonFrameProvider() else {
            updateHover(nil)
            return
        }
        let mouse = NSEvent.mouseLocation
        let screens = NSScreen.screens.map { (frame: $0.frame, visibleFrame: $0.visibleFrame) }
        let hit = MenuBarWidgetLayout.hitFrame(at: mouse, buttonFrame: buttonFrame, screenFrames: screens)
        updateHover(hit)
    }

    private func updateHover(_ anchor: NSRect?) {
        let nowHovering = anchor != nil
        if let anchor {
            lastAnchorFrame = anchor
        }
        guard nowHovering != isHovering else { return }
        isHovering = nowHovering
        onHoverChanged(nowHovering, anchor)
    }
}
