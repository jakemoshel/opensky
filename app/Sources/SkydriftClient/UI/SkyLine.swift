import SwiftUI

/// The Line: one stroke along the bottom edge of a surface that carries its
/// state. A row of dots is its resting place; what happens lights it up.
public enum LineShape: Equatable, Sendable {
    /// At rest: dots only.
    case dotted
    /// On: a lit hairline.
    case flat
    /// Swells with the microphone.
    case ripple
    /// A light travels along it while an action runs.
    case sweep
    /// In two halves, waiting for an answer; `remaining` (0...1) drains away.
    case broken(remaining: Double)
    /// Ends in a small square: stopped.
    case squareEnd
    /// Filled up to a fraction, for downloads.
    case progress(Double)

    var moves: Bool { self == .ripple || self == .sweep }
}

/// The Line's geometry, apart from drawing so it can be tested.
enum LineGeometry {
    /// Loudness samples kept.
    static let points = 24
    static let gap: CGFloat = 16
    static let square: CGFloat = 5
    static let dot: CGFloat = 1.5
    static let pitch: CGFloat = 6
    /// From the bottom edge to the middle of the stroke.
    static let inset: CGFloat = 1.5
    /// Samples between the middle and the ends: a word rolls outward from the middle.
    private static let reach = 10.0

    /// Loudness `age` samples ago, between samples and smoothed over three.
    static func loudness(_ levels: [Double], age: Double) -> Double {
        func sample(_ i: Int) -> Double {
            let at = levels.count - 1 - max(0, i)
            return levels.indices.contains(at) ? min(1, max(0, levels[at])) : 0
        }
        func smooth(_ i: Int) -> Double { (sample(i - 1) + 2 * sample(i) + sample(i + 1)) / 4 }
        let i = Int(age), along = age - Double(i)
        let part = along * along * (3 - 2 * along)  // no corner where two samples meet
        // The square root lifts quiet speech, as hearing does.
        return (smooth(i) * (1 - part) + smooth(i + 1) * part).squareRoot()
    }

    /// The wave, left to right. It rises from the bottom edge, never reaches
    /// the top, and lies flat at both ends. Silence is a straight line.
    static func wave(_ levels: [Double], time: Double, in size: CGSize) -> [CGPoint] {
        let base = size.height - inset, height = max(0, base - Sky.lineWidth)
        let steps = max(24, Int(size.width / 4))
        return (0...steps).map { i in
            let u = Double(i) / Double(steps), fromMiddle = abs(u - 0.5) * 2
            let envelope = pow(max(0, cos(fromMiddle * .pi / 2)), 1.2)
            let swell = 0.60 + 0.27 * sin(2 * .pi * 2.6 * u - 2.1 * time) + 0.13 * sin(2 * .pi * 4.7 * u + 1.4 * time)
            let rise = loudness(levels, age: fromMiddle * reach) * envelope * swell
            return CGPoint(x: size.width * CGFloat(u), y: base - height * CGFloat(min(1, max(0, rise))))
        }
    }

    /// The middles of the dots, evenly spaced and centered.
    static func dots(width: CGFloat) -> [CGFloat] {
        let count = max(1, Int((width - dot) / pitch) + 1)
        let first = (width - CGFloat(count - 1) * pitch) / 2
        return (0..<count).map { first + CGFloat($0) * pitch }
    }

    /// How long the travelling light is.
    static func segment(width: CGFloat) -> CGFloat { max(24, width * 0.36) }

    /// Start and end of the travelling light, clipped to the line.
    static func sweep(phase: Double, width: CGFloat) -> ClosedRange<CGFloat> {
        let segment = segment(width: width)
        let start = CGFloat(phase) * (width + segment) - segment
        return max(0, start)...max(0, min(width, start + segment))
    }

    /// What is left of the two halves, left to right.
    static func broken(remaining: Double, width: CGFloat) -> [ClosedRange<CGFloat>] {
        let end = width * CGFloat(min(1, max(0, remaining)))
        let (a, b) = ((width - gap) / 2, (width + gap) / 2)
        return [0...min(a, end), b...max(b, end)].filter { $0.lowerBound < $0.upperBound }
    }
}

/// Draws the Line on the bottom edge of its frame. It animates only while it
/// ripples or sweeps.
public struct SkyLine: View {
    let shape: LineShape
    let color: Color
    /// Recent loudness, oldest first, read at every frame.
    let levels: () -> [Double]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    public init(_ shape: LineShape, color: Color, levels: @escaping () -> [Double] = { [] }) {
        self.shape = shape
        self.color = color
        self.levels = levels
    }

    public var body: some View {
        Group {
            if reduceMotion {
                TimelineView(.animation(minimumInterval: Sky.Motion.reducedWaveformInterval, paused: shape != .ripple)) { _ in
                    Canvas { context, size in draw(in: context, size: size, time: 0) }
                }
            } else {
                TimelineView(.animation(minimumInterval: Sky.Motion.waveformInterval, paused: !shape.moves)) { timeline in
                    Canvas { context, size in draw(in: context, size: size, time: timeline.date.timeIntervalSinceReferenceDate) }
                }
            }
        }
        .accessibilityHidden(true)
    }

    private func draw(in context: GraphicsContext, size: CGSize, time: Double) {
        let pen = LinePen(context: context, size: size, bloom: scheme == .dark ? 0.55 : 0.28)
        switch shape {
        case .dotted:
            pen.dots(color.opacity(0.9), fading: true)
        case .flat:
            pen.dots(Sky.wave.opacity(0.5), fading: true)
            pen.lit(pen.straight(0...size.width), pen.glow(color), light: pen.glow(color, crest: color))
        case .ripple where reduceMotion:
            // Wider when louder, and no wave.
            let half = size.width / 2, reach = half * CGFloat(0.3 + 0.7 * LineGeometry.loudness(levels(), age: 0))
            pen.dots(Sky.wave.opacity(0.5), fading: true)
            pen.lit(pen.straight(half - reach...half + reach), pen.glow(color, over: half - reach...half + reach))
        case .ripple:
            let points = LineGeometry.wave(levels(), time: time, in: size)
            pen.dots(Sky.wave.opacity(0.5), fading: true)
            pen.water(under: points)
            pen.lit(Self.curve(points), pen.glow(color), light: pen.glow(color, crest: color))
        case .sweep where reduceMotion:
            pen.lit(pen.straight(0...size.width), .color(color), dash: [6, 4])
        case .sweep:
            let phase = time.truncatingRemainder(dividingBy: Sky.Motion.sweep) / Sky.Motion.sweep
            let range = LineGeometry.sweep(phase: phase, width: size.width)
            pen.dots(Sky.wave.opacity(0.7), fading: true)
            pen.lit(pen.straight(range), pen.glow(color, over: range))
        case .broken(let remaining):
            pen.dots(Sky.ink2.opacity(0.6), after: remaining)
            LineGeometry.broken(remaining: remaining, width: size.width).forEach { pen.lit(pen.straight($0), .color(color)) }
        case .squareEnd:
            let side = LineGeometry.square, middle = size.width / 2
            pen.dots(color.opacity(0.6), fading: true, after: 0.5 + Double(side / max(1, size.width)))
            pen.lit(pen.straight(0...middle), pen.fadeIn(color, until: middle), bloom: 0)
            context.fill(Path(CGRect(x: middle - side / 2, y: pen.y + Sky.lineWidth / 2 - side, width: side, height: side)), with: .color(color))
        case .progress(let done):
            pen.dots(Sky.ink2.opacity(0.6), after: done)
            if done > 0 { pen.lit(pen.straight(0...size.width * CGFloat(min(1, done))), .color(color)) }
        }
    }

    /// One smooth path through the points.
    static func curve(_ points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)
        for (a, b) in zip(points, points.dropFirst()) {
            let middle = (a.x + b.x) / 2
            path.addCurve(to: b, control1: CGPoint(x: middle, y: a.y), control2: CGPoint(x: middle, y: b.y))
        }
        return path
    }
}

/// The strokes the Line is made of.
private struct LinePen {
    let context: GraphicsContext
    let size: CGSize
    /// Strength of the soft light around a lit stroke.
    let bloom: Double

    var y: CGFloat { size.height - LineGeometry.inset }

    func straight(_ range: ClosedRange<CGFloat>) -> Path {
        Path { $0.move(to: CGPoint(x: range.lowerBound, y: y)); $0.addLine(to: CGPoint(x: range.upperBound, y: y)) }
    }

    /// The resting dots, from a fraction of the width on; `fading` lets them go before the ends.
    func dots(_ color: Color, fading: Bool = false, after part: Double = 0) {
        let d = LineGeometry.dot, start = part <= 0 ? 0 : size.width * CGFloat(min(1, part)) + LineGeometry.pitch / 2
        for x in LineGeometry.dots(width: size.width) where x >= start {
            let alpha = fading ? min(1, 0.12 + 1.5 * sin(.pi * Double(x / max(1, size.width)))) : 1
            context.fill(Path(ellipseIn: CGRect(x: x - d / 2, y: y - d / 2, width: d, height: d)), with: .color(color.opacity(alpha)))
        }
    }

    /// Clear at the ends with a monochrome crest in the middle.
    func glow(_ color: Color, crest: Color = Sky.crest, over range: ClosedRange<CGFloat>? = nil) -> GraphicsContext.Shading {
        let range = range ?? 0...size.width
        let stops: [Gradient.Stop] = [
            .init(color: Sky.wave.opacity(0), location: 0.02), .init(color: Sky.wave, location: 0.22), .init(color: color, location: 0.36),
            .init(color: crest, location: 0.5),
            .init(color: color, location: 0.64), .init(color: Sky.wave, location: 0.78), .init(color: Sky.wave.opacity(0), location: 0.98),
        ]
        return .linearGradient(Gradient(stops: stops), startPoint: CGPoint(x: range.lowerBound, y: y), endPoint: CGPoint(x: range.upperBound, y: y))
    }

    func fadeIn(_ color: Color, until x: CGFloat) -> GraphicsContext.Shading {
        .linearGradient(Gradient(colors: [color.opacity(0), color]), startPoint: CGPoint(x: 0, y: y), endPoint: CGPoint(x: x * 0.7, y: y))
    }

    /// A stroke with a soft light around it.
    func lit(_ path: Path, _ shading: GraphicsContext.Shading, dash: [CGFloat] = [], bloom: Double? = nil, light: GraphicsContext.Shading? = nil) {
        let style = StrokeStyle(lineWidth: Sky.lineWidth, lineCap: dash.isEmpty ? .round : .butt, lineJoin: .round, dash: dash)
        context.drawLayer { layer in
            layer.opacity = bloom ?? self.bloom
            layer.addFilter(.blur(radius: 2.5))
            layer.stroke(path, with: light ?? shading, style: StrokeStyle(lineWidth: Sky.lineWidth * 2, lineCap: .round, lineJoin: .round, dash: dash))
        }
        context.stroke(path, with: shading, style: style)
    }

    /// The tint between the wave and the edge.
    func water(under points: [CGPoint]) {
        guard let first = points.first, let last = points.last, let top = points.map(\.y).min(), top < y - 0.5 else { return }
        var path = SkyLine.curve(points)
        path.addLine(to: CGPoint(x: last.x, y: size.height))
        path.addLine(to: CGPoint(x: first.x, y: size.height))
        path.closeSubpath()
        context.fill(path, with: .linearGradient(Gradient(colors: [Sky.wave.opacity(0.30), Sky.wave.opacity(0.04)]),
                                                 startPoint: CGPoint(x: 0, y: top), endPoint: CGPoint(x: 0, y: size.height)))
    }
}

/// The Line for what the agent does now. A confirmation drains it.
public struct VoiceLine: View {
    @ObservedObject var model: BuddyModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: BuddyModel) { self.model = model }

    public var body: some View {
        if let confirm = model.confirm {
            TimelineView(.animation(minimumInterval: reduceMotion ? 1 : Sky.Motion.waveformInterval)) { _ in
                SkyLine(.broken(remaining: confirm.remaining(at: BuddyModel.now) / confirm.total), color: Sky.live)
            }
        } else {
            SkyLine(model.pill.line(), color: model.pill.lineColor, levels: { [model] in model.levels })
        }
    }
}

extension View {
    /// The Line along the inside of this surface's bottom edge, between its
    /// rounded corners. `reach` is as high as the wave can get.
    public func voiceEdge(_ model: BuddyModel, radius: CGFloat, reach: CGFloat) -> some View {
        overlay(alignment: .bottom) {
            VoiceLine(model: model).frame(height: reach).padding(.horizontal, radius).allowsHitTesting(false)
        }
    }
}
