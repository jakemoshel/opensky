import SwiftUI

/// Overlay-style brand mark: an O-ring with expressive pill eyes that can stay
/// steady, blink, or look around while working.
public struct OverlayMark: View {
    public enum Motion: Equatable, Sendable { case steady, blink, look }

    let size: CGFloat
    var motion: Motion = .steady
    var filled: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(size: CGFloat = 22, motion: Motion = .steady, filled: Bool = true) {
        self.size = size
        self.motion = motion
        self.filled = filled
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion || motion == .steady)) { timeline in
            let t = reduceMotion || motion == .steady ? 0 : timeline.date.timeIntervalSinceReferenceDate
            let (eyeOffsetX, eyeScaleY) = eyeTransform(at: t)
            Canvas { context, canvasSize in
                let side = min(canvasSize.width, canvasSize.height)
                let rect = CGRect(x: (canvasSize.width - side) / 2, y: (canvasSize.height - side) / 2, width: side, height: side)
                if filled {
                    context.fill(Path(ellipseIn: rect), with: .color(Sky.ink))
                } else {
                    let stroke = max(1.4, side * 0.13)
                    context.stroke(Path(ellipseIn: rect.insetBy(dx: stroke / 2, dy: stroke / 2)),
                                   with: .color(Sky.ink), lineWidth: stroke)
                }
                let eyeW = side * 0.115
                let eyeH = side * 0.24 * eyeScaleY
                let eyeGap = side * 0.095
                let cy = rect.midY
                let leftX = rect.midX - eyeGap / 2 - eyeW + eyeOffsetX * side * 0.07
                let rightX = rect.midX + eyeGap / 2 + eyeOffsetX * side * 0.07
                let eyeColor = filled ? Sky.onFill : Sky.ink
                for x in [leftX, rightX] {
                    let eyeRect = CGRect(x: x, y: cy - eyeH / 2, width: eyeW, height: max(1.2, eyeH))
                    context.fill(Path(roundedRect: eyeRect, cornerRadius: eyeW / 2), with: .color(eyeColor))
                }
            }
            .frame(width: size, height: size)
        }
        .accessibilityHidden(true)
    }

    private func eyeTransform(at time: Double) -> (x: CGFloat, scaleY: CGFloat) {
        switch motion {
        case .steady:
            return (0, 1)
        case .blink:
            let phase = time.truncatingRemainder(dividingBy: 5.4)
            if phase > 4.95 && phase < 5.2 {
                let mid = abs(phase - 5.075) / 0.125
                return (0, max(0.12, CGFloat(mid)))
            }
            return (0, 1)
        case .look:
            let phase = time.truncatingRemainder(dividingBy: 3.5) / 3.5
            let x: CGFloat
            if phase < 0.25 { x = 0 }
            else if phase < 0.45 { x = -1 }
            else if phase < 0.65 { x = 0 }
            else if phase < 0.85 { x = 1 }
            else { x = 0 }
            return (x, 1)
        }
    }
}

/// Overlay's signature 3x3 dot matrix orb (`.orb` / `.working-orb`).
public struct WorkingOrbView: View {
    public enum Mode: Equatable, Sendable { case idle, listening, working }

    let mode: Mode
    var size: CGFloat = 12
    var color: Color = Sky.ink
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(_ mode: Mode = .working, size: CGFloat = 12, color: Color = Sky.ink) {
        self.mode = mode
        self.size = size
        self.color = color
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduceMotion || mode == .idle)) { timeline in
            let t = reduceMotion || mode == .idle ? 0 : timeline.date.timeIntervalSinceReferenceDate
            Canvas { context, canvasSize in
                let gap = max(1, canvasSize.width * 0.12)
                let dot = (min(canvasSize.width, canvasSize.height) - gap * 2) / 3
                for row in 0..<3 {
                    for col in 0..<3 {
                        let diag = Double(row + col)
                        let alpha: Double
                        switch mode {
                        case .idle:
                            alpha = (row == 1 && col == 1) ? 0.85 : 0.28
                        case .listening:
                            let wave = 0.5 + 0.5 * sin(t * 4.5 - diag * 0.7)
                            alpha = 0.22 + 0.78 * wave
                        case .working:
                            let period = 1.6
                            let phase = ((t - diag * 0.2).truncatingRemainder(dividingBy: period) + period)
                                .truncatingRemainder(dividingBy: period) / period
                            let pulse = 0.5 - 0.5 * cos(phase * 2 * .pi)
                            alpha = 0.20 + 0.80 * pulse
                        }
                        let x = CGFloat(col) * (dot + gap)
                        let y = CGFloat(row) * (dot + gap)
                        context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: dot, height: dot)),
                                     with: .color(color.opacity(alpha)))
                    }
                }
            }
            .frame(width: size, height: size)
        }
        .accessibilityHidden(true)
    }
}

/// Overlay status indicator pill (small colored dot + label, `.status`).
public struct OverlayStatusBadge: View {
    public enum Tone { case neutral, active, warning, danger }
    let text: String
    var tone: Tone = .neutral

    public init(_ text: String, tone: Tone = .neutral) {
        self.text = text
        self.tone = tone
    }

    private var dotColor: Color {
        switch tone {
        case .neutral: return Sky.faint
        case .active: return Sky.running
        case .warning: return Sky.warning
        case .danger: return Sky.delete
        }
    }

    public var body: some View {
        HStack(spacing: 5) {
            Circle().fill(dotColor).frame(width: 6, height: 6)
            Text(text).font(Sky.small).foregroundStyle(tone == .active ? Sky.running : Sky.ink2).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Overlay floating panel card (`--surface-elevated` / `.a-panel`): 12 pt radius, crisp 1px border.
public struct OverlayPanelModifier: ViewModifier {
    var radius: CGFloat = Sky.Radius.panelCard
    @Environment(\.colorSchemeContrast) private var contrast

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background { shape.fill(Sky.raised) }
            .clipShape(shape)
            .overlay { shape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: 1) }
    }
}

extension View {
    public func overlayPanel(radius: CGFloat = Sky.Radius.panelCard) -> some View {
        modifier(OverlayPanelModifier(radius: radius))
    }
}
