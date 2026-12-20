import AppKit
import SwiftUI

extension Color {
    /// One color per appearance, from two hex values.
    public init(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                ? NSColor(hex: dark, alpha: darkAlpha) : NSColor(hex: light, alpha: lightAlpha)
        })
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

/// Shared design tokens for the workspace and its floating overlays.
public enum Sky {
    public static let panel = Color(light: 0xF5F5F5, dark: 0x0C0C0E)
    public static let raised = Color(light: 0xFFFFFF, dark: 0x121214)
    public static let ink = Color(light: 0x0A0A0A, dark: 0xF5F5F5)
    public static let ink2 = Color(light: 0x52525B, dark: 0xA1A1AA)
    /// Decorative marks and faint metadata. Use ink2 for essential text.
    public static let faint = Color(light: 0x71717A, dark: 0x71717A)
    public static let live = Color(light: 0x171717, dark: 0xF4F4F5)
    public static let onFill = Color(light: 0xFFFFFF, dark: 0x0A0A0A)
    public static let delete = Color(light: 0xB91C1C, dark: 0xF87171)
    public static let running = Color(light: 0x15803D, dark: 0x4ADE80)
    public static let warning = Color(light: 0xD97706, dark: 0xFBBF24)

    public static let wave = Color(light: 0x71717A, dark: 0xA1A1AA)
    public static let crest = Color(light: 0x171717, dark: 0xF4F4F5)

    public static func hairline(increasedContrast: Bool) -> Color {
        let alpha: CGFloat = increasedContrast ? 0.45 : 0.12
        return Color(light: 0x17171C, dark: 0xF8FAFC, lightAlpha: alpha, darkAlpha: alpha)
    }

    public static let quiet = Color(light: 0x17171C, dark: 0xF4F4F5, lightAlpha: 0.055, darkAlpha: 0.085)
    public static let selected = Color(light: 0x17171C, dark: 0xF4F4F5, lightAlpha: 0.075, darkAlpha: 0.10)
    public static let segActive = Color(light: 0xFFFFFF, dark: 0x2A2A2F)
    public static let composer = Color(light: 0xF5F5F5, dark: 0x18181B)

    /// These surfaces sit over other apps, so they ignore the appearance.
    public static let captionPanel = Color(nsColor: NSColor(hex: 0x111113))
    public static let captionInk = Color(nsColor: NSColor(hex: 0xF5F5F5))
    public static let notePanel = Color(nsColor: NSColor(hex: 0xFAFAFA))
    public static let noteInk = Color(nsColor: NSColor(hex: 0x0A0A0A))
    public static func captionBorder(increasedContrast: Bool = false) -> Color {
        Color(nsColor: NSColor(hex: 0xFFFFFF, alpha: increasedContrast ? 0.45 : 0.14))
    }

    public static let body = Font.system(size: 13), strong = Font.system(size: 13, weight: .semibold)
    /// The command bar.
    public static let hero = Font.system(size: 15)
    public static func editorial(_ size: CGFloat) -> Font { .system(size: size, design: .serif) }
    public static let small = Font.system(size: 11), title = Font.system(size: 20, weight: .semibold)
    /// Measured values only: `212 ms`, `64%`, `381 / 465 MB`.
    public static let data = Font.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit()

    /// `body` and `strong` for measuring text before it is drawn.
    static let bodyMetrics = NSFont.systemFont(ofSize: 13)
    public static let heroMetrics = NSFont.systemFont(ofSize: 15)
    static let strongMetrics = NSFont.systemFont(ofSize: 13, weight: .semibold)

    /// How opaque `panel` is over the material.
    public static let panelTint = 0.97
    /// The Line's stroke.
    public static let lineWidth: CGFloat = 1.5

    public enum Radius {
        public static let panel: CGFloat = 12, control: CGFloat = 7
    }

    public enum Space {
        public static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 16, xl: CGFloat = 24
    }

    public enum Motion {
        /// The pill changes width.
        public static let pill = Animation.spring(response: 0.28, dampingFraction: 0.86)
        /// Switches and selection.
        public static let control = Animation.spring(response: 0.18, dampingFraction: 0.9)
        /// Brackets close in on a target.
        public static let callout = Animation.easeOut(duration: 0.14)
        /// One pass of the acting sweep, seconds.
        public static let sweep = 1.6
        /// The pill's spring has settled after this many seconds.
        static let pillSettle = 0.4
        public static let waveformInterval = 1.0 / 30
        public static let reducedWaveformInterval = 0.25
        public static let pressedOpacity = 0.7

        public static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        /// Callouts and answer cards leave with this.
        static func fade(reduced: Bool) -> Animation { .easeOut(duration: reduced ? 0.1 : 0.2) }
    }
}

/// Color presets for teaching callouts. Captions keep their own colors.
/// `cyan` is stored in settings, so it keeps its id.
public enum OverlayColor: String, CaseIterable, Identifiable, Sendable {
    case cyan, emerald, amber, rose, highContrast

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .cyan: return "Sky"
        case .emerald: return "Emerald"
        case .amber: return "Amber"
        case .rose: return "Rose"
        case .highContrast: return "High contrast"
        }
    }

    public var hex: UInt32 {
        switch self {
        case .cyan: return 0x8CCBF2
        case .emerald: return 0x3FCF8E
        case .amber: return 0xF0B83A
        case .rose: return 0xFF7C93
        case .highContrast: return 0xFFFFFF
        }
    }

    public var color: Color { Color(nsColor: NSColor(hex: hex)) }
    /// Stroke of a box, points.
    public var stroke: CGFloat { self == .highContrast ? 3 : 2 }
    /// The 1 pt outline around every stroke, so it reads on any app.
    var edge: Color { self == .highContrast ? .black : Sky.captionPanel.opacity(0.6) }
}

/// The material behind floating panels. SwiftUI's own version dims while the
/// window is inactive, and these panels never make the app active.
struct PanelMaterial: NSViewRepresentable {
    let radius: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }

    func updateNSView(_ v: NSVisualEffectView, context: Context) { v.maskImage = Self.mask(radius) }

    /// Clipping a behind-window material needs a mask image; a layer clip leaves square corners.
    private static func mask(_ r: CGFloat) -> NSImage {
        let side = r * 2 + 1
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        image.resizingMode = .stretch
        return image
    }
}

/// Material, then a tinted panel, then a 1 px hairline. Solid with Reduce Transparency.
struct SkySurface: ViewModifier {
    let radius: CGFloat
    let corners: RoundedCornerStyle
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: corners)
        content
            .background {
                if !solid { PanelMaterial(radius: radius) }
                shape.fill(Sky.raised.opacity(solid ? 1 : Sky.panelTint))
            }
            .overlay { shape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: 1 / scale).allowsHitTesting(false) }
    }
}

extension View {
    /// The surface of the pill and the popover.
    /// Circular corners make a capsule.
    public func skySurface(radius: CGFloat = Sky.Radius.panel, corners: RoundedCornerStyle = .continuous) -> some View {
        modifier(SkySurface(radius: radius, corners: corners))
    }
}

/// A 1 px divider.
public struct Hairline: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale
    public init() {}
    public var body: some View {
        Rectangle().fill(Sky.hairline(increasedContrast: contrast == .increased))
            .frame(height: 1 / scale)
            .accessibilityHidden(true)
    }
}

/// The one button: filled for the main action, else with a hairline border.
public struct SkyButton: ButtonStyle {
    let fill: Color?
    let pill: Bool

    public init(fill: Color? = nil, pill: Bool = false) {
        self.fill = fill
        self.pill = pill
    }

    public func makeBody(configuration: Configuration) -> some View {
        SkyButtonBody(configuration: configuration, fill: fill, pill: pill)
    }
}

private struct SkyButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let fill: Color?
    let pill: Bool
    @State private var hovers = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var scale
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: pill ? 14 : Sky.Radius.control, style: .continuous)
        configuration.label
            .font(fill == nil ? Sky.body : Sky.strong)
            .lineLimit(1)
            .foregroundStyle(fill == nil ? Sky.ink : Sky.onFill)
            .padding(.horizontal, Sky.Space.m)
            .frame(height: pill ? 28 : 27)
            .fixedSize()
            .background { shape.fill(fill ?? Sky.raised) }
            .overlay {
                if fill == nil {
                    shape.fill(hovers && enabled ? Sky.selected : .clear)
                    shape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: 1 / scale)
                }
            }
            .contentShape(shape)
            .opacity(!enabled ? 0.5 : configuration.isPressed ? Sky.Motion.pressedOpacity : 1)
            .onHover { hovers = $0 }
    }
}

/// A custom segmented control with a lifted active pill and native accessibility.
public struct SkySegments<Value: Hashable>: View {
    let label: String
    let options: [(value: Value, name: String)]
    let compact: Bool
    @Binding var selection: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(_ label: String, selection: Binding<Value>, options: [(Value, String)], compact: Bool = false) {
        self.label = label
        self.options = options.map { (value: $0.0, name: $0.1) }
        self.compact = compact
        _selection = selection
    }

    public var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let on = option.value == selection
                Button { selection = option.value } label: {
                    Text(option.name)
                        .font(compact ? Sky.small : Sky.body)
                        .foregroundStyle(on ? Sky.ink : Sky.ink2)
                        .lineLimit(1).fixedSize()
                        .padding(.horizontal, compact ? 9 : Sky.Space.m)
                        .frame(height: compact ? 20 : 22)
                        .background { if on { Capsule().fill(Sky.segActive).shadow(color: .black.opacity(0.12), radius: 1.5, y: 1) } }
                        .contentShape(Capsule())
                }
                .buttonStyle(Pressable())
            }
        }
        .padding(2)
        .background { Capsule(style: .circular).fill(Sky.quiet) }
        .animation(reduceMotion ? nil : Sky.Motion.control, value: selection)
        .accessibilityRepresentation {
            Picker(label, selection: $selection) {
                ForEach(options, id: \.value) { Text($0.name).tag($0.value) }
            }
        }
    }
}

/// One choice of many, behind the same button as everything else.
public struct SkyMenu<Value: Hashable>: View {
    let label: String
    let options: [(value: Value, name: String)]
    @Binding var selection: Value

    public init(_ label: String, selection: Binding<Value>, options: [(Value, String)]) {
        self.label = label
        self.options = options.map { (value: $0.0, name: $0.1) }
        _selection = selection
    }

    private var current: String { options.first { $0.value == selection }?.name ?? "\(selection)" }

    public var body: some View {
        Menu {
            Picker(label, selection: $selection) {
                ForEach(options, id: \.value) { Text($0.name).tag($0.value) }
            }
            .pickerStyle(.inline).labelsHidden()
        } label: {
            HStack(spacing: 6) {
                Text(current)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(Sky.ink2)
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(SkyButton())
        .fixedSize()
        .accessibilityLabel(label)
        .accessibilityValue(current)
    }
}

private struct SkyField: ViewModifier {
    @FocusState private var focused: Bool
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous)
        content
            .textFieldStyle(.plain)
            .font(Sky.body)
            .focused($focused)
            .padding(.horizontal, Sky.Space.s)
            .frame(height: 26)
            .background { shape.fill(Sky.composer) }
            .overlay {
                shape.strokeBorder(focused ? Sky.live : Sky.hairline(increasedContrast: contrast == .increased), lineWidth: focused ? Sky.lineWidth : 1 / scale)
            }
    }
}

extension View {
    /// A one-line text field: a quiet fill, and an accent border with the keyboard.
    public func skyField() -> some View { modifier(SkyField()) }

    /// A card on `panel`.
    public func skyCard() -> some View { modifier(SkyCard()) }
}

private struct SkyCard: ViewModifier {
    @Environment(\.displayScale) private var scale
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Sky.Radius.panel, style: .continuous)
        content
            .background { shape.fill(Sky.raised) }
            .overlay { shape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: 1 / scale).allowsHitTesting(false) }
    }
}
