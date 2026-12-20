import AppKit
import SkydriftClient
import SwiftUI

/// Recovery actions that preserve the app's existing macOS grants.
@MainActor
struct PermissionRescueRow: View {
    var visible = PermissionsModel.canRelaunch
    var reveal: @MainActor () -> Void = { NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL]) }
    var reopen: @MainActor () -> Void = { PermissionsModel.relaunch() }

    var body: some View {
        if visible {
            HStack(spacing: Sky.Space.s) {
                Button("Show in Finder") { reveal() }
                    .buttonStyle(SkyButton(pill: true))
                    .help("Find the installed OpenSkyDrive app to add in System Settings")
                Spacer(minLength: 0)
                Button("Reopen OpenSkyDrive") { reopen() }
                    .buttonStyle(SkyButton(pill: true))
                    .help("Restart OpenSkyDrive so it can read the current macOS permissions")
            }
        }
    }
}

/// Floating non-activating helper docked beneath System Settings while the user
/// grants Accessibility or Screen Recording, auto-dismissing once allowed.
@MainActor
final class PermissionHelperController {
    private var panel: NSPanel?
    private var timer: Timer?
    private var kind: PermissionsModel.Kind?
    private weak var permissions: PermissionsModel?
    private var dismissAt: Date?

    func show(for kind: PermissionsModel.Kind, permissions: PermissionsModel) {
        guard kind == .accessibility || kind == .screen else { return }
        self.kind = kind
        self.permissions = permissions
        self.dismissAt = nil
        let view = LivePermissionHelperView(kind: kind, permissions: permissions, close: { [weak self] in self?.hide() })
        let host = NSHostingView(rootView: view)
        let size = PermissionHelperView.size(showRescue: PermissionsModel.canRelaunch)
        host.frame = CGRect(origin: .zero, size: size)

        let p: NSPanel
        if let existing = panel {
            p = existing
            p.contentView = host
        } else {
            p = NSPanel(contentRect: CGRect(origin: .zero, size: size),
                        styleMask: [.nonactivatingPanel, .borderless],
                        backing: .buffered, defer: false)
            p.level = .floating
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isMovableByWindowBackground = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.contentView = host
            panel = p
        }
        reposition(size: size)
        p.orderFrontRegardless()

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick(size: size) }
        }
    }

    func hide() {
        timer?.invalidate()
        timer = nil
        dismissAt = nil
        panel?.orderOut(nil)
    }

    private func tick(size: CGSize) {
        guard let kind, let permissions else { return hide() }
        permissions.refresh()
        if permissions.granted.contains(kind) {
            if dismissAt == nil { dismissAt = Date().addingTimeInterval(1.5) }
            if let deadline = dismissAt, Date() >= deadline { hide(); return }
        } else {
            dismissAt = nil
        }
        reposition(size: size)
    }

    private func reposition(size: CGSize) {
        guard let panel, let primary = NSScreen.screens.first else { return }
        let visible = primary.visibleFrame
        let origin: CGPoint
        if let settings = Self.systemSettingsFrame(screenHeight: primary.frame.height) {
            let x = min(max(settings.midX - size.width / 2, visible.minX + 12), visible.maxX - size.width - 12)
            let below = settings.minY - size.height - 12
            let y = below >= visible.minY + 12 ? below : min(settings.maxY + 12, visible.maxY - size.height - 12)
            origin = CGPoint(x: x.rounded(), y: y.rounded())
        } else {
            origin = CGPoint(x: (visible.maxX - size.width - 24).rounded(), y: (visible.maxY - size.height - 64).rounded())
        }
        panel.setFrame(CGRect(origin: origin, size: size), display: true)
    }

    /// System Settings window frame in AppKit coordinates, or nil when closed.
    private static func systemSettingsFrame(screenHeight: CGFloat) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let names: Set<String> = ["System Settings", "System Preferences"]
        for w in list {
            guard let owner = w[kCGWindowOwnerName as String] as? String, names.contains(owner),
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary),
                  r.width >= 300, r.height >= 200 else { continue }
            return CGRect(x: r.minX, y: screenHeight - r.maxY, width: r.width, height: r.height)
        }
        return nil
    }
}

@MainActor
private struct LivePermissionHelperView: View {
    let kind: PermissionsModel.Kind
    @ObservedObject var permissions: PermissionsModel
    let close: () -> Void

    var body: some View {
        PermissionHelperView(kind: kind, allowed: permissions.granted.contains(kind),
                             rescue: PermissionRescueRow(), close: close)
    }
}

@MainActor
struct PermissionHelperView: View {
    let kind: PermissionsModel.Kind
    let allowed: Bool
    let rescue: PermissionRescueRow
    let close: () -> Void

    static func size(showRescue: Bool) -> CGSize {
        CGSize(width: 376, height: showRescue ? 150 : 104)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.s) {
            HStack(spacing: Sky.Space.s) {
                OverlayMark(size: 20)
                    .accessibilityHidden(true)
                Text(allowed ? "\(kind.rawValue) allowed" : "Enable \(kind.rawValue)")
                    .font(Sky.strong)
                    .foregroundStyle(Sky.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if allowed {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Sky.running)
                        .accessibilityHidden(true)
                }
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Sky.ink2)
                        .frame(width: 24, height: 24)
                        .background { Circle().fill(Sky.quiet) }
                        .contentShape(Circle())
                }
                .buttonStyle(Pressable())
                .accessibilityLabel("Close permission helper")
                .help("Close permission helper")
            }
            if allowed {
                Text("OpenSkyDrive is ready to use \(kind.rawValue).")
                    .font(Sky.small).foregroundStyle(Sky.ink2)
            } else {
                Text("Turn on OpenSkyDrive in the list. If it’s missing, use + to add the app from Finder.")
                    .font(Sky.body).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true)
                rescue
            }
        }
        .padding(Sky.Space.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlayPanel()
        .buttonStyle(SkyButton())
    }
}
