import AppKit
import SkydriftClient
import SwiftUI

/// Lets the popover give the field the keyboard.
@MainActor
final class RequestFieldFocus {
    weak var view: NSTextView?
    func take() {
        guard let view else { return }
        view.window?.makeFirstResponder(view)
    }
}

/// The command bar: one rounded field with the microphone, Send, and the Line
/// along its bottom edge. It grows from one to four lines, then scrolls.
/// Return sends, Shift-Return adds a line.
struct CommandBar: View {
    static let radius: CGFloat = 24
    private static let inset: CGFloat = 6
    static let button: CGFloat = 36

    @ObservedObject var state: AppState
    @ObservedObject var buddy: BuddyModel
    @Binding var text: String
    var prompt = "What should I do?"
    var focus: RequestFieldFocus?
    let send: () -> Void
    @State private var height = RequestEditor.height(lines: 1)

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            RequestEditor(text: $text, height: $height, focus: focus, label: prompt, send: send)
                .frame(height: height)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(status ?? prompt).font(Sky.hero).foregroundStyle(status == nil ? Sky.ink2 : Sky.ink)
                            .lineLimit(1).truncationMode(hearing ? .head : .middle)
                            .allowsHitTesting(false).accessibilityHidden(status == nil || hearing)
                    }
                }
                .padding(.vertical, (Self.button - RequestEditor.height(lines: 1)) / 2)
            if text.isEmpty, status != nil, !hearing, let ms = state.request?.milliseconds {
                Text("\(ms) ms").font(Sky.data).foregroundStyle(Sky.ink2).fixedSize().frame(height: Self.button)
                    .help("From your request to the first finished action")
            }
            Button(action: state.toggle) {
                Label(state.canStop ? "Stop" : "Speak", systemImage: state.canStop ? "stop.fill" : "mic.fill")
                    .font(Sky.strong).fixedSize()
                    .padding(.horizontal, 12).frame(height: Self.button)
                    .foregroundStyle(state.canStop ? Sky.onFill : Sky.ink)
                    .background(state.canStop ? Sky.live : Sky.quiet, in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .help(state.canStop ? "Stop this task (tap Command)" : "Start listening")
            if !empty {
                RoundButton(symbol: "arrow.up", tint: Sky.onFill, fill: Sky.live, action: send)
                    .accessibilityLabel("Send")
                    .help("Send, Return")
            }
        }
        .padding(.vertical, Self.inset)
        .padding(.trailing, Self.inset)
        .padding(.leading, Sky.Space.l)
        .background { Color.clear.voiceEdge(buddy, radius: Self.radius, reach: 14) }
    }

    /// The status is a sentence the user is still saying.
    private var hearing: Bool {
        if case .hearing = buddy.pill { return true }
        return false
    }

    /// What Skydrift heard or does, in the empty field. Nil invites a request.
    private var status: String? {
        switch buddy.pill {
        case .idle, .listening: return nil
        case .hearing(let words): return words
        case .heard(let words): return "“\(words)”"
        case .preparing, .acting, .confirm, .stopped, .control: return buddy.pill.text
        }
    }
}

/// A round icon button of the command bar.
struct RoundButton: View {
    let symbol: String
    let tint: Color
    let fill: Color
    let action: () -> Void
    @State private var hovers = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .medium)).foregroundStyle(tint)
                .frame(width: CommandBar.button, height: CommandBar.button)
                .background { Circle().fill(fill) }
                .overlay { if hovers && enabled { Circle().fill(Sky.quiet) } }
                .contentShape(Circle())
        }
        .buttonStyle(Pressable())
        .onHover { hovers = $0 }
    }
}

private struct RequestEditor: NSViewRepresentable {
    static let maxLines = 4
    static let font = Sky.heroMetrics

    static func height(lines: Int) -> CGFloat { (NSLayoutManager().defaultLineHeight(for: font) * CGFloat(lines)).rounded(.up) }

    @Binding var text: String
    @Binding var height: CGFloat
    let focus: RequestFieldFocus?
    let label: String
    let send: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.delegate = context.coordinator
        view.font = Self.font
        view.textColor = NSColor(Sky.ink)
        view.insertionPointColor = NSColor(Sky.live)
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.setAccessibilityLabel(label)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView else { return }
        focus?.view = view
        if view.string != text, !view.hasMarkedText() { view.string = text }
        context.coordinator.measure(view)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RequestEditor
        init(_ parent: RequestEditor) { self.parent = parent }

        func textDidChange(_ n: Notification) {
            guard let view = n.object as? NSTextView else { return }
            parent.text = view.string
            measure(view)
        }

        /// Not called while an input method composes, so Return confirms there.
        func textView(_ view: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                view.insertNewlineIgnoringFieldEditor(nil)
            } else {
                parent.send()
            }
            return true
        }

        func measure(_ view: NSTextView) {
            guard let layout = view.layoutManager, let container = view.textContainer else { return }
            layout.ensureLayout(for: container)
            let needed = layout.usedRect(for: container).height.rounded(.up)
            let next = min(RequestEditor.height(lines: RequestEditor.maxLines), max(RequestEditor.height(lines: 1), needed))
            guard abs(next - parent.height) > 0.5 else { return }
            let parent = parent
            DispatchQueue.main.async { parent.height = next }  // never during a view update
        }
    }
}
