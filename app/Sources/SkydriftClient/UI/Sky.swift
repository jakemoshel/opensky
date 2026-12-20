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

/// OpenSkyDrive's shared native interface and overlay tokens.
///
/// Neutrals carry the interface and a light sky blue, anchored on #D6ECFB and
/// #38BDF8, is the only accent. State is told by the Line's shape and by words.
/// Red marks failures and deletion. Green marks completed calls and reachable local servers.
public enum Sky {
    public static let panel = Color(light: 0xF6F7F8, dark: 0x111316)
    public static let ink = Color(light: 0x17191C, dark: 0xF8FAFC)
    public static let ink2 = Color(light: 0x50555D, dark: 0xB1B7C0)
    public static let live = Color(light: 0x005C80, dark: 0x38BDF8)
    public static let delete = Color(light: 0xA32A24, dark: 0xF58A7E)
    /// A dot next to words that say the same, never text.
    public static let running = Color(light: 0x005C80, dark: 0x38BDF8)
    /// Text on a `live` or `delete` fill.
    public static let onFill = Color(light: 0xFFFFFF, dark: 0x111316)
    /// Cards and fields that sit on `panel`.
    public static let raised = Color(light: 0xFFFFFF, dark: 0x1D2024)

    /// The Line's own tones, never used for text: its body, and its peak.
    public static let wave = Color(light: 0x38BDF8, dark: 0x38BDF8)
    public static let crest = Color(light: 0x005C80, dark: 0xD6ECFB)

    /// Borders and dividers: `ink` at 12%, or 45% with Increase Contrast.
    public static func hairline(increasedContrast: Bool) -> Color {
        Color(light: 0x17191C, dark: 0xF8FAFC, lightAlpha: increasedContrast ? 0.45 : 0.12,
              darkAlpha: increasedContrast ? 0.45 : 0.12)
    }

    /// The resting fill of round buttons and segmented tracks.
    public static let quiet = Color(light: 0x17191C, dark: 0xF8FAFC, lightAlpha: 0.06, darkAlpha: 0.09)
    /// The fill of a selected segment, a sidebar row or a lit button, under `ink` or `live`.
    public static let selected = Color(light: 0x38BDF8, dark: 0x38BDF8, lightAlpha: 0.26, darkAlpha: 0.26)

    /// Callouts and answer cards sit on other apps, so their colors ignore the appearance.
    public static let captionPanel = Color(nsColor: NSColor(hex: 0x15171D))
    public static let captionInk = Color(nsColor: NSColor(hex: 0xF8FAFC))
    /// Notes beside marked words: light, like a paper slip, on light and dark pages alike.
    public static let notePanel = Color(nsColor: NSColor(hex: 0xEAF5FD))
    public static let noteInk = Color(nsColor: NSColor(hex: 0x17191C))
    /// Subtle edge on dark overlay cards (`AnswerCard`, `CaptionView`), stronger with Increase Contrast.
    public static func captionBorder(increasedContrast: Bool = false) -> Color {
        Color(nsColor: NSColor(hex: 0xFFFFFF, alpha: increasedContrast ? 0.45 : 0.14))
    }

    public static let body = Font.system(size: 13), strong = Font.system(size: 13, weight: .semibold)
    /// The command bar.
    public static let hero = Font.system(size: 15)
    public static let small = Font.system(size: 11), title = Font.system(size: 20, weight: .semibold)
    /// Measured values only: `212 ms`, `64%`, `381 / 465 MB`.
    public static let data = Font.system(size: 11, weight: .medium, design: .monospaced).monospacedDigit()

    /// `body` and `strong` for measuring text before it is drawn.
    static let bodyMetrics = NSFont.systemFont(ofSize: 13)
    public static let heroMetrics = NSFont.systemFont(ofSize: 15)
    static let strongMetrics = NSFont.systemFont(ofSize: 13, weight: .semibold)

    /// How opaque `panel` is over the material.
    public static let panelTint = 0.88
    /// The Line's stroke.
    public static let lineWidth: CGFloat = 1.5

    public enum Radius {
        public static let panel: CGFloat = 16, control: CGFloat = 8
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
        case .cyan: return 0x38BDF8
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

/// Material, then `panel` at 88%, then a 1 px hairline. Solid with Reduce Transparency.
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
                shape.fill(Sky.panel.opacity(solid ? 1 : Sky.panelTint))
            }
            .overlay { shape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased), lineWidth: 1 / scale) }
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
    var fill: Color?
    public init(fill: Color? = nil) { self.fill = fill }
    public func makeBody(configuration: Configuration) -> some View { SkyButtonBody(configuration: configuration, fill: fill) }
}

private struct SkyButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let fill: Color?
    @State private var hovers = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Sky.Radius.control)
        configuration.label
            .font(fill == nil ? Sky.body : Sky.strong)
            .lineLimit(1)
            .foregroundStyle(fill == nil ? Sky.ink : Sky.onFill)
            .padding(.horizontal, Sky.Space.m)
            .frame(height: 27)
            .fixedSize()
            .background { if let fill { shape.fill(fill) } else if hovers && enabled { shape.fill(Sky.quiet) } }
            .overlay { if fill == nil { shape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased)) } }
            .contentShape(shape)
            .opacity(!enabled ? 0.5 : configuration.isPressed ? Sky.Motion.pressedOpacity : 1)
            .onHover { hovers = $0 }
    }
}

/// Two or three choices in a row. The system's own segmented control takes
/// the accent color of the Mac, which clashes with the powder blue.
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
                        .background { if on { Capsule(style: .circular).fill(Sky.selected) } }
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
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous)
        content
            .textFieldStyle(.plain)
            .font(Sky.body)
            .focused($focused)
            .padding(.horizontal, Sky.Space.s)
            .frame(height: 26)
            .background { shape.fill(Sky.quiet) }
            .overlay {
                shape.strokeBorder(focused ? Sky.live : Sky.hairline(increasedContrast: contrast == .increased), lineWidth: focused ? Sky.lineWidth : 1)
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
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Sky.Radius.panel, style: .continuous)
        content
            .background { shape.fill(Sky.raised) }
            .overlay { shape.strokeBorder(Sky.hairline(increasedContrast: contrast == .increased)) }
    }
}
