import AgentStatusCore
import SwiftUI

extension Color {
    static let workingOrange = Color(red: 1.0, green: 0.56, blue: 0.14)
}

enum WidgetFormat: String, CaseIterable, Identifiable {
    case vertical
    case horizontal
    case grid
    case star

    var id: String { rawValue }

    var label: String {
        switch self {
        case .vertical: return "Vertical Pill"
        case .horizontal: return "Horizontal Pill"
        case .grid: return "2×2 Grid"
        case .star: return "4-Point Star"
        }
    }
}

enum MenuBarStyle: String, CaseIterable, Identifiable {
    case compact
    case expanded

    var id: String { rawValue }

    var label: String {
        switch self {
        case .compact: return "Compact"
        case .expanded: return "Expanded"
        }
    }
}

enum HoverStyle: String, CaseIterable, Identifiable {
    case unified
    case perLight

    var id: String { rawValue }

    var label: String {
        switch self {
        case .unified: return "Unified"
        case .perLight: return "Per Light"
        }
    }
}

enum QuietModeDuration: Int, CaseIterable, Identifiable {
    case fifteenMinutes = 900
    case thirtyMinutes = 1800
    case oneHour = 3600
    case twoHours = 7200

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .fifteenMinutes: return "For 15 minutes"
        case .thirtyMinutes: return "For 30 minutes"
        case .oneHour: return "For 1 hour"
        case .twoHours: return "For 2 hours"
        }
    }
}

enum WorkingTimeout: Int, CaseIterable, Identifiable {
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case oneHour = 3600
    case never = 0

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .fiveMinutes: return "5 minutes"
        case .fifteenMinutes: return "15 minutes"
        case .oneHour: return "1 hour"
        case .never: return "Never"
        }
    }
}

/// Used for both the working border and the idle base border.
enum BorderStyle: String, CaseIterable, Identifiable {
    case off
    case `static`
    case pulsing

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return "Off"
        case .static: return "Static"
        case .pulsing: return "Pulsing"
        }
    }
}

enum BaseBorderIntensity: String, CaseIterable, Identifiable {
    case subtle
    case strong

    var id: String { rawValue }

    var label: String {
        switch self {
        case .subtle: return "Subtle"
        case .strong: return "Strong"
        }
    }
}

enum BaseBorderColor: String, CaseIterable, Identifiable {
    case rainbow
    case blue
    case green
    case red
    case beige
    case purple

    var id: String { rawValue }

    var label: String {
        switch self {
        case .rainbow: return "Rainbow"
        case .blue: return "Blue"
        case .green: return "Green"
        case .red: return "Red"
        case .beige: return "Beige"
        case .purple: return "Purple"
        }
    }

    var swiftUIColor: Color {
        switch self {
        case .rainbow: return Color(red: 0.30, green: 0.65, blue: 1.00)
        case .blue: return Color(red: 0.30, green: 0.65, blue: 1.00)
        case .green: return Color(red: 0.20, green: 0.85, blue: 0.52)
        case .red: return Color(red: 0.96, green: 0.34, blue: 0.38)
        case .beige: return Color(red: 0.86, green: 0.78, blue: 0.64)
        case .purple: return Color(red: 0.70, green: 0.44, blue: 1.00)
        }
    }

    static let rainbowColors: [Color] = [
        Color(red: 1.00, green: 0.35, blue: 0.45),
        Color(red: 1.00, green: 0.72, blue: 0.25),
        Color(red: 0.30, green: 0.88, blue: 0.55),
        Color(red: 0.28, green: 0.68, blue: 1.00),
        Color(red: 0.72, green: 0.42, blue: 1.00),
        Color(red: 1.00, green: 0.35, blue: 0.45),
    ]
}

enum LightGlowStyle: String, CaseIterable, Identifiable {
    case `static`
    case pulsing

    var id: String { rawValue }

    var label: String {
        switch self {
        case .static: return "Static"
        case .pulsing: return "Pulsing"
        }
    }
}

enum HotkeyOrder: String, CaseIterable, Identifiable {
    case latestFirst
    case earliestFirst

    var id: String { rawValue }

    var label: String {
        switch self {
        case .latestFirst: return "Latest → Earliest"
        case .earliestFirst: return "Earliest → Latest"
        }
    }
}

enum WidgetTheme: String, CaseIterable, Identifiable {
    case dark
    case light
    case system

    var id: String { rawValue }

    var label: String {
        switch self {
        case .dark: return "Dark"
        case .light: return "Light"
        case .system: return "System"
        }
    }

    func isLight(for colorScheme: ColorScheme) -> Bool {
        switch self {
        case .dark: return false
        case .light: return true
        case .system: return colorScheme == .light
        }
    }
}

enum PillSize: String, CaseIterable, Identifiable {
    case compact
    case medium
    case large

    var id: String { rawValue }

    var label: String {
        switch self {
        case .compact: return "Compact"
        case .medium: return "Medium"
        case .large: return "Large"
        }
    }

    var ledDiameter: CGFloat {
        switch self {
        case .compact: return 18
        case .medium: return 26
        case .large: return 34
        }
    }

    var glowFrame: CGFloat {
        switch self {
        case .compact: return 24
        case .medium: return 34
        case .large: return 44
        }
    }

    var spacing: CGFloat {
        switch self {
        case .compact: return 8
        case .medium: return 10
        case .large: return 12
        }
    }

    var verticalPadding: CGFloat {
        switch self {
        case .compact: return 10
        case .medium: return 12
        case .large: return 14
        }
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .compact: return 9
        case .medium: return 11
        case .large: return 13
        }
    }

    var badgeSize: CGFloat {
        switch self {
        case .compact: return 12
        case .medium: return 15
        case .large: return 18
        }
    }

    var gripDotSize: CGFloat {
        switch self {
        case .compact: return 2.5
        case .medium: return 3.0
        case .large: return 3.5
        }
    }

    var gridCornerRadius: CGFloat {
        switch self {
        case .compact: return 16
        case .medium: return 20
        case .large: return 24
        }
    }

    var starArmOffset: CGFloat {
        ledDiameter * 1.05
    }

    var starLobeRadius: CGFloat {
        glowFrame / 2.0 + 7.0
    }

    var starCanvasSize: CGFloat {
        2.0 * (starArmOffset + starLobeRadius)
    }
}

extension LightStatus {
    var swiftUIColor: Color {
        switch self {
        case .done: return Color(red: 0.20, green: 0.85, blue: 0.52) // 🟢
        case .failed: return Color(red: 0.96, green: 0.32, blue: 0.34) // 🔴
        case .question: return Color(red: 0.28, green: 0.62, blue: 1.00) // 🔵
        case .approval: return Color(red: 0.99, green: 0.78, blue: 0.20) // 🟡
        }
    }

    var nsColor: NSColor {
        switch self {
        case .done: return NSColor(calibratedRed: 0.20, green: 0.85, blue: 0.52, alpha: 1.0)
        case .failed: return NSColor(calibratedRed: 0.96, green: 0.32, blue: 0.34, alpha: 1.0)
        case .question: return NSColor(calibratedRed: 0.28, green: 0.62, blue: 1.00, alpha: 1.0)
        case .approval: return NSColor(calibratedRed: 0.99, green: 0.78, blue: 0.20, alpha: 1.0)
        }
    }

    var sfSymbolName: String {
        switch self {
        case .done: return "checkmark"
        case .failed: return "xmark"
        case .question: return "questionmark"
        case .approval: return "hand.raised.fill"
        }
    }

    /// Slightly deeper accent for crisp contrast on Light theme badges.
    var lightThemeAccent: Color {
        switch self {
        case .done: return Color(red: 0.08, green: 0.56, blue: 0.32)
        case .failed: return Color(red: 0.80, green: 0.16, blue: 0.18)
        case .question: return Color(red: 0.10, green: 0.42, blue: 0.84)
        case .approval: return Color(red: 0.70, green: 0.48, blue: 0.02)
        }
    }
}

/// Smooth rounded 4-point star housing where each lobe cradles one circular LED.
struct FourPointStarShape: Shape {
    let armOffset: CGFloat
    let lobeRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        let cx = rect.midX
        let cy = rect.midY
        let d = armOffset
        let r = lobeRadius
        let w = d * 0.40 // inward star waist control offset

        let topCenter = CGPoint(x: cx, y: cy - d)
        let rightCenter = CGPoint(x: cx + d, y: cy)
        let bottomCenter = CGPoint(x: cx, y: cy + d)
        let leftCenter = CGPoint(x: cx - d, y: cy)

        func point(center: CGPoint, degrees: CGFloat) -> CGPoint {
            let rad = degrees * .pi / 180.0
            return CGPoint(x: center.x + r * cos(rad), y: center.y + r * sin(rad))
        }

        var path = Path()
        path.move(to: point(center: topCenter, degrees: 205))
        path.addArc(center: topCenter, radius: r, startAngle: .degrees(205), endAngle: .degrees(335), clockwise: false)
        path.addQuadCurve(to: point(center: rightCenter, degrees: 295), control: CGPoint(x: cx + w, y: cy - w))
        path.addArc(center: rightCenter, radius: r, startAngle: .degrees(295), endAngle: .degrees(65), clockwise: false)
        path.addQuadCurve(to: point(center: bottomCenter, degrees: 25), control: CGPoint(x: cx + w, y: cy + w))
        path.addArc(
            center: bottomCenter, radius: r, startAngle: .degrees(25), endAngle: .degrees(155), clockwise: false)
        path.addQuadCurve(to: point(center: leftCenter, degrees: 115), control: CGPoint(x: cx - w, y: cy + w))
        path.addArc(center: leftCenter, radius: r, startAngle: .degrees(115), endAngle: .degrees(245), clockwise: false)
        path.addQuadCurve(to: point(center: topCenter, degrees: 205), control: CGPoint(x: cx - w, y: cy - w))
        path.closeSubpath()
        return path
    }
}

/// Animation state for one frame of the widget housing.
private struct Pulse {
    var showWorking: Bool
    var phase: Double
    var rainbowAngle: Double = 0
}

struct PillView: View {
    @ObservedObject var store: StatusStore
    @Environment(\.colorScheme) private var colorScheme

    let onClickLight: (LightStatus) -> Void
    let onHoverLight: (LightStatus, Int, Bool) -> Void
    let onHoverWorking: (Bool) -> Void

    private static let darkHousingFill = Color(nsColor: NSColor(calibratedWhite: 0.09, alpha: 0.88))
    private static let lightHousingFill = Color(nsColor: NSColor(calibratedWhite: 0.96, alpha: 0.94))

    private var isLightTheme: Bool {
        store.widgetTheme.isLight(for: colorScheme)
    }

    var body: some View {
        let size = store.pillSize
        let format = store.widgetFormat
        let borderStyle = store.workingBorderStyle
        let showWorkingBorder = store.isWorking && borderStyle != .off
        let shouldPulseWorking = showWorkingBorder && borderStyle == .pulsing
        let shouldPulseBase = !showWorkingBorder && store.baseBorderStyle == .pulsing

        Group {
            // Only mounted while pulsing so the idle widget costs no CPU and snaps back to static.
            if shouldPulseWorking || shouldPulseBase {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    let pulse =
                        shouldPulseWorking
                        // smooth 0...1 breathing wave
                        ? Pulse(showWorking: true, phase: 0.5 + 0.5 * sin(t * 3.2))
                        // gentle idle breathing wave + slowly rotating rainbow
                        : Pulse(
                            showWorking: false,
                            phase: 0.5 + 0.5 * sin(t * 2.0),
                            rainbowAngle: (t * 36.0).truncatingRemainder(dividingBy: 360.0)
                        )
                    widgetBody(format: format, size: size, pulse: pulse)
                }
            } else {
                widgetBody(format: format, size: size, pulse: Pulse(showWorking: showWorkingBorder, phase: 0.72))
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            onHoverWorking(hovering)
        }
        .padding(12)
    }

    @ViewBuilder
    private func widgetBody(format: WidgetFormat, size: PillSize, pulse: Pulse) -> some View {
        switch format {
        case .vertical:
            pill(vertical: true, size: size, pulse: pulse)
        case .horizontal:
            pill(vertical: false, size: size, pulse: pulse)
        case .grid:
            gridHousing(size: size, pulse: pulse)
        case .star:
            starHousing(size: size, pulse: pulse)
        }
    }

    private func pill(vertical: Bool, size: PillSize, pulse: Pulse) -> some View {
        let layout =
            vertical
            ? AnyLayout(VStackLayout(spacing: size.spacing))
            : AnyLayout(HStackLayout(spacing: size.spacing))
        return layout {
            gripDots(horizontal: vertical, size: size, pulse: pulse)
                .padding(vertical ? .top : .leading, 2)
            ForEach(Array(LightStatus.allCases.enumerated()), id: \.element.id) { index, status in
                led(status: status, index: index, size: size)
            }
        }
        .padding(vertical ? .vertical : .horizontal, size.verticalPadding)
        .padding(vertical ? .horizontal : .vertical, size.horizontalPadding)
        .background(housingBackground(shape: Capsule(style: .continuous), pulse: pulse))
    }

    private func gridHousing(size: PillSize, pulse: Pulse) -> some View {
        VStack(spacing: size.spacing) {
            gripDots(horizontal: true, size: size, pulse: pulse)
                .padding(.top, 1)
            HStack(spacing: size.spacing) {
                led(status: .done, index: 0, size: size)
                led(status: .failed, index: 1, size: size)
            }
            HStack(spacing: size.spacing) {
                led(status: .question, index: 2, size: size)
                led(status: .approval, index: 3, size: size)
            }
        }
        .padding(.vertical, size.verticalPadding)
        .padding(.horizontal, size.verticalPadding)
        .background(
            housingBackground(
                shape: RoundedRectangle(cornerRadius: size.gridCornerRadius, style: .continuous),
                pulse: pulse
            )
        )
    }

    private func starHousing(size: PillSize, pulse: Pulse) -> some View {
        let canvas = size.starCanvasSize
        let d = size.starArmOffset
        let starShape = FourPointStarShape(armOffset: d, lobeRadius: size.starLobeRadius)

        return ZStack {
            housingBackground(shape: starShape, pulse: pulse)

            // Center grip dot
            Circle()
                .fill(gripColor(pulse))
                .frame(width: size.gripDotSize * 1.4, height: size.gripDotSize * 1.4)

            // Top: Done (🟢), Right: Approval (🟡), Bottom: Failed (🔴), Left: Question (🔵)
            led(status: .done, index: 0, size: size).offset(x: 0, y: -d)
            led(status: .approval, index: 3, size: size).offset(x: d, y: 0)
            led(status: .failed, index: 1, size: size).offset(x: 0, y: d)
            led(status: .question, index: 2, size: size).offset(x: -d, y: 0)
        }
        .frame(width: canvas, height: canvas)
    }

    private func gripDots(horizontal: Bool, size: PillSize, pulse: Pulse) -> some View {
        let color = gripColor(pulse)
        let layout =
            horizontal
            ? AnyLayout(HStackLayout(spacing: size.gripDotSize))
            : AnyLayout(VStackLayout(spacing: size.gripDotSize))
        return layout {
            ForEach(0..<3, id: \.self) { _ in
                Circle().fill(color).frame(width: size.gripDotSize, height: size.gripDotSize)
            }
        }
    }

    private func gripColor(_ pulse: Pulse) -> Color {
        if pulse.showWorking {
            return Color.workingOrange.opacity(0.45 + 0.50 * pulse.phase)
        }
        return isLightTheme ? Color.black.opacity(0.28) : Color.white.opacity(0.26)
    }

    private func housingBackground<S: Shape>(shape: S, pulse: Pulse) -> some View {
        let showWorking = pulse.showWorking
        let pulsePhase = pulse.phase
        let fill = isLightTheme ? Self.lightHousingFill : Self.darkHousingFill
        let idleBorder = isLightTheme ? Color.black.opacity(0.15) : Color.white.opacity(0.18)
        let showBase = !showWorking && store.baseBorderStyle != .off
        let isStrong = store.baseBorderIntensity == .strong
        let isRainbow = store.baseBorderColor == .rainbow
        let animateOpacity = store.baseBorderStyle == .pulsing && !isRainbow
        let glowFactor = animateOpacity ? (0.45 + 0.55 * pulsePhase) : 1.0
        let rimFactor = animateOpacity ? (0.60 + 0.40 * pulsePhase) : 1.0
        let glowOpacity = (isStrong ? 0.52 : 0.24) * glowFactor
        let glowWidth: CGFloat = isStrong ? 4.0 : 2.4
        let glowBlur: CGFloat = isStrong ? 4.2 : 2.4
        let rimOpacity = (isStrong ? 0.94 : 0.58) * rimFactor
        let rimWidth: CGFloat = isStrong ? 2.0 : 1.3
        let rainbow = AngularGradient(
            gradient: Gradient(colors: BaseBorderColor.rainbowColors),
            center: .center,
            angle: .degrees(pulse.rainbowAngle)
        )

        return ZStack {
            // Soft drop shadow locked to the housing shape (interior erased so housing translucency
            // is unchanged and the pulsing border glow sits cleanly above the shadow).
            ZStack {
                shape
                    .fill(Color.black)
                    .shadow(
                        color: Color.black.opacity(isLightTheme ? 0.22 : 0.42),
                        radius: 5,
                        x: 0,
                        y: 2
                    )
                shape
                    .fill(Color.black)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()

            if showWorking {
                shape
                    .stroke(
                        Color.workingOrange.opacity(0.20 + 0.35 * pulsePhase),
                        lineWidth: 2.5 + 2.0 * pulsePhase
                    )
                    .blur(radius: 2.5 + 2.5 * pulsePhase)
            } else if showBase {
                Group {
                    if store.baseBorderColor == .rainbow {
                        shape
                            .stroke(rainbow, lineWidth: glowWidth)
                            .opacity(glowOpacity)
                            .blur(radius: glowBlur)
                    } else {
                        shape
                            .stroke(store.baseBorderColor.swiftUIColor.opacity(glowOpacity), lineWidth: glowWidth)
                            .blur(radius: glowBlur)
                    }
                }
                .padding(12)
                .drawingGroup()
                .padding(-12)
            }

            shape
                .fill(fill)
                .overlay {
                    if showWorking {
                        shape.stroke(
                            Color.workingOrange.opacity(0.55 + 0.42 * pulsePhase),
                            lineWidth: 2.0
                        )
                    } else if showBase {
                        if store.baseBorderColor == .rainbow {
                            shape
                                .stroke(rainbow, lineWidth: rimWidth)
                                .opacity(rimOpacity)
                        } else {
                            shape.stroke(
                                store.baseBorderColor.swiftUIColor.opacity(rimOpacity),
                                lineWidth: rimWidth
                            )
                        }
                    } else {
                        shape.stroke(idleBorder, lineWidth: 1.0)
                    }
                }
        }
    }

    private func led(status: LightStatus, index: Int, size: PillSize) -> some View {
        LEDButton(
            status: status,
            size: size,
            count: store.events(for: status).count,
            glowStyle: store.lightGlowStyle,
            isLightTheme: isLightTheme,
            showSymbol: store.showLEDSymbols,
            onClick: { onClickLight(status) },
            onHoverChanged: { hovering in
                onHoverLight(status, index, hovering)
            }
        )
    }
}

private final class LEDVisualState: ObservableObject {
    @Published var isHovering = false
}

private struct LEDButton: View {
    let status: LightStatus
    let size: PillSize
    let count: Int
    let glowStyle: LightGlowStyle
    let isLightTheme: Bool
    let showSymbol: Bool
    let onClick: () -> Void
    let onHoverChanged: (Bool) -> Void

    @StateObject private var visual = LEDVisualState()

    private var isLit: Bool { count > 0 }

    var body: some View {
        Button(action: onClick) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    // Ambient outer glow when lit
                    if isLit {
                        if glowStyle == .pulsing {
                            TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { context in
                                let t = context.date.timeIntervalSinceReferenceDate
                                let phase = 0.5 + 0.5 * sin(t * 3.0)
                                Circle()
                                    .fill(status.swiftUIColor.opacity(0.24 + 0.28 * phase))
                                    .frame(width: size.glowFrame, height: size.glowFrame)
                                    .blur(radius: 3.5 + 2.5 * phase)
                            }
                        } else {
                            Circle()
                                .fill(status.swiftUIColor.opacity(0.40))
                                .frame(width: size.glowFrame, height: size.glowFrame)
                                .blur(radius: 4.5)
                        }
                    }

                    // Main LED lens
                    Circle()
                        .fill(ledFill)
                        .frame(width: size.ledDiameter, height: size.ledDiameter)
                        .overlay(
                            Circle()
                                .stroke(
                                    isLit
                                        ? (isLightTheme ? Color.black.opacity(0.18) : Color.white.opacity(0.55))
                                        : status.swiftUIColor.opacity(
                                            visual.isHovering ? 0.45 : (isLightTheme ? 0.30 : 0.20)),
                                    lineWidth: isLit ? 1.2 : 1.0
                                )
                        )
                        .overlay(
                            // Specular glass highlight
                            Circle()
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color.white.opacity(isLit ? 0.55 : (isLightTheme ? 0.35 : 0.12)), .clear,
                                        ],
                                        startPoint: .topLeading,
                                        endPoint: .center
                                    )
                                )
                                .frame(width: size.ledDiameter * 0.78, height: size.ledDiameter * 0.78)
                                .offset(x: -1, y: -1)
                        )
                        .overlay(
                            Group {
                                if showSymbol {
                                    Image(systemName: status.sfSymbolName)
                                        .font(.system(size: size.ledDiameter * 0.44, weight: .bold))
                                        .foregroundStyle(symbolColor)
                                        .shadow(
                                            color: isLit ? Color.black.opacity(0.32) : .clear, radius: 1, x: 0, y: 0.5)
                                }
                            }
                        )
                        .scaleEffect(visual.isHovering ? 1.08 : 1.0)
                        .animation(.easeOut(duration: 0.12), value: visual.isHovering)
                }
                .frame(width: size.glowFrame, height: size.glowFrame)

                // Stack count badge when > 1 event shares this light
                if count > 1 {
                    Text("\(min(count, 9))")
                        .font(.system(size: size.badgeSize * 0.65, weight: .bold))
                        .foregroundStyle(isLightTheme ? .white : .black)
                        .frame(width: size.badgeSize, height: size.badgeSize)
                        .background(Circle().fill(isLightTheme ? Color.black.opacity(0.84) : Color.white.opacity(0.95)))
                        .offset(x: 2, y: -2)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            visual.isHovering = hovering
            onHoverChanged(hovering)
        }
    }

    private var symbolColor: Color {
        if isLit {
            switch status {
            case .done, .approval:
                return Color.black.opacity(0.76)
            case .failed, .question:
                return Color.white.opacity(0.96)
            }
        }
        return isLightTheme ? Color.black.opacity(0.30) : Color.white.opacity(0.28)
    }

    private var ledFill: AnyShapeStyle {
        if isLit {
            return AnyShapeStyle(
                RadialGradient(
                    colors: [
                        Color.white.opacity(0.85),
                        status.swiftUIColor,
                        status.swiftUIColor.opacity(0.82),
                    ],
                    center: UnitPoint(x: 0.35, y: 0.30),
                    startRadius: 1,
                    endRadius: size.ledDiameter * 0.62
                )
            )
        } else {
            return AnyShapeStyle(
                RadialGradient(
                    colors: [
                        status.swiftUIColor.opacity(visual.isHovering ? 0.24 : 0.11),
                        isLightTheme ? Color(white: 0.85) : Color(white: 0.14),
                    ],
                    center: .center,
                    startRadius: 1,
                    endRadius: size.ledDiameter * 0.56
                )
            )
        }
    }
}
