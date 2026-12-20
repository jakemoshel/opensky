import SkydriftClient
import SwiftUI

/// A short loop that shows what one permission is for, drawn with the same
/// pointer, brackets and Line the app uses while it works.
struct PermissionArt: View {
    let kind: PermissionsModel.Kind
    private static let loop = 4.0
    /// The moment that says the most, for Reduce Motion.
    private static let still = 0.62
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        TimelineView(.animation(minimumInterval: Sky.Motion.waveformInterval, paused: reduceMotion)) { timeline in
            let t = reduceMotion ? Self.still
                : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: Self.loop) / Self.loop
            switch kind {
            case .accessibility: ClickArt(t: t)
            case .screen: SeeArt(t: t)
            case .microphone: HearArt(t: t)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 104)
        .background { RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous).fill(Sky.composer) }
        .clipShape(RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous)
                .strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: 1 / displayScale)
        }
        .accessibilityHidden(true)
    }
}

/// 0 before `from`, 1 after `to`, eased in between.
private func ease(_ t: Double, _ from: Double, _ to: Double) -> Double {
    let x = min(1, max(0, (t - from) / (to - from)))
    return x * x * (3 - 2 * x)
}

/// A small window of some other app.
private struct MiniWindow<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 3) { ForEach(0..<3, id: \.self) { _ in Circle().fill(Sky.faint.opacity(0.65)).frame(width: 4, height: 4) } }
                .padding(6)
            content
        }
        .frame(width: 132, height: 80, alignment: .topLeading)
        .background { RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Sky.raised) }
        .overlay { RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: 1 / displayScale) }
    }
}

private struct TextLine: View {
    let width: CGFloat
    var body: some View { Capsule().fill(Sky.faint.opacity(0.32)).frame(width: width, height: 4) }
}

/// The pointer travels to a button, the brackets close in, and it is pressed.
private struct ClickArt: View {
    let t: Double

    var body: some View {
        let arrive = ease(t, 0.08, 0.42), pressed = t > 0.5 && t < 0.92
        ZStack(alignment: .topLeading) {
            MiniWindow {
                VStack(alignment: .leading, spacing: 6) {
                    TextLine(width: 84)
                    TextLine(width: 60)
                }
                .padding(.horizontal, 10)
            }
            RoundedRectangle(cornerRadius: 4, style: .continuous).fill(pressed ? Sky.live : Sky.selected)
                .frame(width: 40, height: 16)
                .overlay { Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(Sky.onFill).opacity(pressed ? 1 : 0) }
                .overlay {
                    CornerBrackets(spread: 4 + 8 * (1 - ease(t, 0.36, 0.48)))
                        .stroke(Sky.live, lineWidth: Sky.lineWidth).opacity(ease(t, 0.34, 0.42) * (1 - ease(t, 0.9, 0.96)))
                }
                .offset(x: 80, y: 54)
            Image(systemName: "cursorarrow").font(.system(size: 16)).foregroundStyle(Sky.ink)
                .offset(x: 16 + 86 * arrive, y: 42 + 20 * arrive - 12 * sin(.pi * arrive))
                .opacity(1 - ease(t, 0.94, 1))
        }
        .frame(width: 132, height: 80)
        .frame(maxHeight: .infinity)
    }
}

/// A light passes over a window, and what it crossed is understood.
private struct SeeArt: View {
    let t: Double

    var body: some View {
        let seen = ease(t, 0.1, 0.55), fade = 1 - ease(t, 0.92, 1)
        MiniWindow {
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 3).fill(Sky.quiet).frame(width: 36, height: 36)
                    .overlay { Image(systemName: "photo").font(.system(size: 13)).foregroundStyle(Sky.ink2) }
                VStack(alignment: .leading, spacing: 6) {
                    TextLine(width: 62)
                    TextLine(width: 50)
                    TextLine(width: 56)
                    TextLine(width: 34)
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, 10)
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(LinearGradient(colors: [Sky.live.opacity(0), Sky.live.opacity(0.12)], startPoint: .top, endPoint: .bottom))
                .frame(height: 26)
                .overlay(alignment: .bottom) { Rectangle().fill(Sky.live).frame(height: Sky.lineWidth) }
                .offset(y: -26 + 106 * seen)
                .opacity(seen < 1 ? 1 : 0)
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            CornerBrackets(spread: 5 + 6 * (1 - ease(t, 0.5, 0.6)))
                .stroke(Sky.running, lineWidth: Sky.lineWidth).opacity(ease(t, 0.5, 0.58) * fade)
        }
        .frame(maxHeight: .infinity)
    }
}

/// The Line swells with a voice, and the words appear.
private struct HearArt: View {
    let t: Double
    private static let words = ["Scroll", "down"]

    var body: some View {
        let spoken = 1 - ease(t, 0.5, 0.66)
        VStack(spacing: Sky.Space.s) {
            Image(systemName: "mic").font(.system(size: 15, weight: .medium)).foregroundStyle(Sky.live)
            HStack(spacing: 4) {
                ForEach(Array(Self.words.enumerated()), id: \.offset) { i, word in
                    Text(word).font(Sky.strong).foregroundStyle(Sky.ink)
                        .opacity(ease(t, 0.2 + 0.18 * Double(i), 0.28 + 0.18 * Double(i)) * (1 - ease(t, 0.94, 1)))
                }
            }
            SkyLine(.ripple, color: Sky.live, levels: { (0..<24).map { (0.45 + 0.4 * sin(Double($0) * 0.9 + t * 25)) * spoken } })
                .frame(width: 132, height: 22)
        }
        .frame(maxHeight: .infinity)
    }
}
