import AppKit
import SkydriftClient
import SkydriftCore
import SwiftUI

/// The popover's window: it takes the keyboard without making the app active.
final class PopoverPanel: ControlPanel {
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { onCancel?() }
}

/// Shows the popover under the menu-bar icon. Only the user closes it: a
/// click, Esc, or the icon. The agent's clicks in other apps do not.
@MainActor
final class PopoverController {
    let panel = PopoverPanel(owner: "popover", level: .popUpMenu)
    private let state: AppState
    private let field = RequestFieldFocus()
    private var anchor: NSStatusBarButton?
    private var outsideClicks: Any?
    /// The agent is typing and has the keyboard that was ours.
    private var lent = false
    private static let gap: CGFloat = 6

    init(state: AppState, open: @escaping (AppWindow) -> Void) {
        self.state = state
        let view = PopoverView(state: state, buddy: state.overlay.model, field: field, open: open)
        panel.contentView = FirstClickHostingView(rootView: view.background(SizeReader { [weak self] in self?.resize($0) }))
        panel.onCancel = { [weak self] in self?.close() }
        panel.setAccessibilityLabel("OpenSkyDiver")
        state.lendKeys = { [weak self] in self?.lendKeys() }
        state.returnKeys = { [weak self] in self?.returnKeys() }
    }

    func toggle(below button: NSStatusBarButton) { panel.isVisible ? close() : open(below: button) }

    private func open(below button: NSStatusBarButton) {
        anchor = button
        state.permissions.refresh()
        state.refreshAccount()
        resize(panel.contentView?.fittingSize ?? panel.frame.size)
        panel.orderFrontRegardless()
        panel.makeKey()
        field.take()
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            guard e.cgEvent?.getIntegerValueField(.eventSourceUserData) != Skydrift.eventTag else { return }
            MainActor.assumeIsolated { self?.close() }
        }
    }

    func close() {
        lent = false
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        panel.orderOut(nil)
    }

    /// The panel hangs from the icon; its content decides its height.
    private func resize(_ size: CGSize) {
        guard size.width > 0, size.height > 0, let anchor, let bar = anchor.window, let screen = bar.screen else { return }
        let icon = bar.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let visible = screen.visibleFrame.insetBy(dx: Sky.Space.s, dy: 0)
        let x = max(visible.minX, min(icon.midX - size.width / 2, visible.maxX - size.width))
        let next = CGRect(x: x, y: min(icon.minY, visible.maxY) - Self.gap - size.height, width: size.width, height: size.height)
        guard next != panel.frame else { return }
        panel.setFrame(next, display: true)
        panel.invalidateShadow()
    }

    // MARK: - Sharing the keyboard with the agent

    private func lendKeys() {
        lent = lent || panel.isKeyWindow
        OwnWindows.resignKeyFocus()
    }

    private func returnKeys() {
        guard lent else { return }
        lent = false
        guard panel.isVisible, NSApp.keyWindow == nil else { return }
        panel.makeKey()
        field.take()
    }
}

/// Reports the size its container takes.
struct SizeReader: View {
    let onChange: (CGSize) -> Void
    var body: some View {
        GeometryReader { g in
            Color.clear
                .onAppear { onChange(g.size) }
                .onChange(of: g.size) { _, size in onChange(size) }
        }
    }
}
