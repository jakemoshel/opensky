import SwiftUI

/// The desktop mark: a monochrome disc with two cutout eyes.
public struct OverlayMark: View {
    public enum Expression: Equatable { case steady, blink, look }

    private let size: CGFloat
    private let expression: Expression
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(size: CGFloat = 18, expression: Expression = .steady) {
        self.size = size
        self.expression = expression
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduceMotion || expression == .steady)) { context in
            let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 5)
            let blinking = !reduceMotion && expression == .blink && phase < 0.14
            let shift = !reduceMotion && expression == .look ? CGFloat(sin(phase * 2 * .pi / 5)) * size * 0.07 : 0
            Circle().fill(Sky.live)
                .overlay {
                    HStack(spacing: size * 0.10) {
                        ForEach(0..<2, id: \.self) { _ in
                            Capsule().fill(Sky.onFill)
                                .frame(width: size * 0.085, height: blinking ? size * 0.06 : size * 0.22)
                        }
                    }
                    .offset(x: shift)
                }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Nine dots, lit diagonally while work is underway. The static pattern is
/// available to callers and used automatically with Reduce Motion.
public struct WorkingOrbView: View {
    private let size: CGFloat
    private let tint: Color
    private let animating: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(size: CGFloat = 12, tint: Color = Sky.live, animating: Bool = true) {
        self.size = size
        self.tint = tint
        self.animating = animating
    }

    public var body: some View {
        let moves = animating && !reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !moves)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            Canvas { context, _ in
                let dot = size * 0.21
                let step = (size - dot) / 2
                for row in 0..<3 {
                    for column in 0..<3 {
                        let diagonal = Double(row + column)
                        let wave = (cos(2 * .pi * (time / 1.2 - diagonal * 0.16)) + 1) / 2
                        let alpha = moves ? 0.25 + 0.75 * wave * wave : 1 - diagonal * 0.16
                        let rect = CGRect(x: CGFloat(column) * step, y: CGFloat(row) * step, width: dot, height: dot)
                        context.fill(Path(ellipseIn: rect), with: .color(tint.opacity(alpha)))
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

public struct OverlayStatusBadge: View {
    let title: String
    let color: Color

    public init(_ title: String, color: Color = Sky.running) {
        self.title = title
        self.color = color
    }

    public var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(title).font(Sky.small.weight(.semibold)).foregroundStyle(Sky.ink2)
        }
    }
}

extension View {
    public func overlayPanel() -> some View { skyCard() }
}
