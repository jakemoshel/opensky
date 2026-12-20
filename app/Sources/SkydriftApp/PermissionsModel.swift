import AVFoundation
import AppKit
import SkydriftClient
import SwiftUI

/// The three macOS permissions, checked every second while they are on screen.
/// Checking never prompts.
@MainActor
final class PermissionsModel: ObservableObject {
    enum Kind: String, CaseIterable, Identifiable {
        case accessibility = "Accessibility", screen = "Screen Recording", microphone = "Microphone"
        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .accessibility: return "cursorarrow.click"
            case .screen: return "display"
            case .microphone: return "mic"
            }
        }

        var reason: String {
            switch self {
            case .accessibility: return "Clicks, types, and scrolls for you."
            case .screen: return "Reads the screen to locate and mark controls."
            case .microphone: return "Optional for voice. You can always type."
            }
        }

        /// What it is for and what happens with it, for the first run.
        var why: String {
            switch self {
            case .accessibility: return "Moves the pointer, clicks, types, and scrolls for you. It also finds the buttons on your screen by name."
            case .screen: return "Takes a picture of your screen while it works. The picture goes to the AI you connect."
            case .microphone: return "Hears your requests while it is on. Speech becomes text on this Mac."
            }
        }

        var pane: URL {
            let name: String
            switch self {
            case .accessibility: name = "Privacy_Accessibility"
            case .screen: name = "Privacy_ScreenCapture"
            case .microphone: name = "Privacy_Microphone"
            }
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(name)")!
        }
    }

    @Published private(set) var granted: Set<Kind> = []
    /// Screen Recording was just allowed, but this process started without it.
    @Published private(set) var needsRelaunch = false
    /// Called with the permissions that were granted or taken away.
    var onChange: ((Set<Kind>) -> Void)?
    private let defaults: UserDefaults
    private let sample: Bool
    private let helper = PermissionHelperController()
    private var timer: Timer?
    private var viewers = 0

    init(defaults: UserDefaults, sample: Bool = false) {
        self.defaults = defaults
        self.sample = sample
        granted = sample ? [] : Self.current()
    }

    var missing: Bool { granted.count < Kind.allCases.count }

    private static func current() -> Set<Kind> {
        Set(Kind.allCases.filter { kind in
            switch kind {
            case .accessibility: return Permissions.accessibilityGranted
            case .screen: return Permissions.screenRecordingGranted
            case .microphone: return Permissions.microphoneGranted
            }
        })
    }

    func refresh() {
        guard !sample else { return }
        let now = Self.current()
        let relaunch = !now.contains(.screen) && asked(.screen) && Self.seesOtherWindows()
        if relaunch != needsRelaunch { needsRelaunch = relaunch }
        guard now != granted else { return }
        let changed = now.symmetricDifference(granted)
        granted = now
        onChange?(changed)
    }

    /// Poll while a view that lists the permissions is on screen.
    func watch() {
        viewers += 1
        refresh()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func unwatch() {
        viewers = max(0, viewers - 1)
        guard viewers == 0 else { return }
        timer?.invalidate()
        timer = nil
    }

    func asked(_ kind: Kind) -> Bool { defaults.bool(forKey: "asked.\(kind.rawValue)") }

    /// The macOS prompt the first time, which also lists Skydrift in System
    /// Settings; the exact Settings pane after that, since macOS asks once.
    func allow(_ kind: Kind) {
        guard !sample else { return }
        let first = kind == .microphone ? Permissions.microphoneStatus == .notDetermined : !asked(kind)
        objectWillChange.send()
        defaults.set(true, forKey: "asked.\(kind.rawValue)")
        guard first else {
            NSWorkspace.shared.open(kind.pane)
            if kind == .accessibility || kind == .screen { helper.show(for: kind, permissions: self) }
            return
        }
        switch kind {
        case .accessibility:
            Permissions.requestAccessibilityAccess()
            helper.show(for: kind, permissions: self)
        case .screen:
            Permissions.requestScreenRecordingAccess()
            helper.show(for: kind, permissions: self)
        case .microphone:
            Task {
                _ = await Permissions.requestMicrophoneAccess()
                refresh()
            }
        }
    }

    /// macOS hides the window titles of other apps until it allows recording,
    /// and that answer is live, unlike `CGPreflightScreenCaptureAccess`.
    private static func seesOtherWindows() -> Bool {
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let own = ProcessInfo.processInfo.processIdentifier
        return info.contains { w in
            w[kCGWindowLayer as String] as? Int == 0 && w[kCGWindowOwnerPID as String] as? pid_t != own
                && !(w[kCGWindowName as String] as? String ?? "").isEmpty
        }
    }

    /// False for a bare executable, which Launch Services cannot reopen.
    static var canRelaunch: Bool { Bundle.main.bundlePath.hasSuffix(".app") }

    static func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, error in
            DispatchQueue.main.async {
                if let error { NSLog("Skydrift: relaunch failed: %@", error.localizedDescription) } else { NSApp.terminate(nil) }
            }
        }
    }

}

/// One permission: its reason, and Allow or "Allowed".
struct PermissionRow: View {
    let kind: PermissionsModel.Kind
    @ObservedObject var permissions: PermissionsModel

    var body: some View {
        HStack(spacing: Sky.Space.m) {
            Image(systemName: kind.symbol)
                .font(.system(size: 16, weight: .medium)).foregroundStyle(Sky.live)
                .frame(width: 24).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Sky.Space.xs) {
                Text(kind.rawValue).font(Sky.strong).foregroundStyle(Sky.ink)
                Text(kind.reason).font(Sky.small).foregroundStyle(Sky.ink2)
            }
            Spacer(minLength: 0)
            PermissionButton(kind: kind, permissions: permissions)
        }
        .frame(minHeight: 32)
    }
}

/// Allow, Relaunch, or "Allowed".
struct PermissionButton: View {
    let kind: PermissionsModel.Kind
    @ObservedObject var permissions: PermissionsModel

    var body: some View {
        if permissions.granted.contains(kind) {
            Done("Allowed").accessibilityLabel("\(kind.rawValue) allowed")
        } else if kind == .screen, permissions.needsRelaunch, PermissionsModel.canRelaunch {
            Button("Relaunch") { PermissionsModel.relaunch() }
                .help("macOS applies this permission when OpenSkyDrive starts again")
        } else {
            let title = permissions.asked(kind) ? "Open Settings" : "Allow"
            Button(title) { permissions.allow(kind) }
                .accessibilityLabel("\(title) for \(kind.rawValue)")
        }
    }
}
