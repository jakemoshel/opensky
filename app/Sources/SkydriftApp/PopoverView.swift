import SkydriftClient
import SkydriftCore
import SwiftUI

/// A compact workspace: composer, current status, and optional routing controls.
struct PopoverView: View {
    static let width: CGFloat = 468

    @ObservedObject var state: AppState
    @ObservedObject var buddy: BuddyModel
    let field: RequestFieldFocus
    let open: (AppWindow) -> Void
    /// The app menu is open because Background needs an app.
    @State private var pickingApp = false
    @State private var showsControls: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var backgroundWaits = false

    init(state: AppState, buddy: BuddyModel, field: RequestFieldFocus, showsControls: Bool = false,
         open: @escaping (AppWindow) -> Void = { _ in }) {
        self.state = state
        self.buddy = buddy
        self.field = field
        self.open = open
        _showsControls = State(initialValue: showsControls)
    }

    var body: some View {
        VStack(spacing: Sky.Space.s) {
            header
            CommandBar(state: state, buddy: buddy, text: $state.draft, focus: field, send: send)
            if let problem { notice(problem).overlayPanel() }
            if showsControls { strip.overlayPanel() }
            footer
        }
        .padding(10)
        .skySurface(radius: 16)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var header: some View {
        HStack(spacing: Sky.Space.s) {
            OverlayMark(size: 18, expression: .blink)
            Text("OpenSkyDrive").font(Sky.strong).foregroundStyle(Sky.ink)
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(Sky.ink2)
                .accessibilityHidden(true)
            switch buddy.pill {
            case .preparing, .heard, .acting:
                OverlayStatusBadge("Working")
            case .listening, .hearing:
                OverlayStatusBadge("Listening")
            case .confirm:
                OverlayStatusBadge("Needs approval", color: Sky.warning)
            case .stopped:
                OverlayStatusBadge("Stopped", color: Sky.faint)
            case .control:
                OverlayStatusBadge("Manual control", color: Sky.faint)
            case .idle:
                if case .connecting = state.status {
                    OverlayStatusBadge("Connecting", color: Sky.faint)
                } else {
                    OverlayStatusBadge("Ready", color: Sky.faint)
                }
            }
            Spacer(minLength: 0)
            StripButton(symbol: "clock.arrow.circlepath") { open(.history) }
                .accessibilityLabel("Task history").help("Task history")
            StripButton(symbol: "list.bullet.rectangle") { openSettings(.logs) }
                .accessibilityLabel("Model Logs").help("Model Logs")
            StripButton(symbol: "gearshape") { open(.settings) }
                .accessibilityLabel("Settings").help("Settings")
        }
        .padding(.horizontal, Sky.Space.xs)
        .frame(height: 26)
    }

    private var footer: some View {
        HStack(spacing: Sky.Space.l) {
            Button {
                withAnimation(reduceMotion ? nil : Sky.Motion.control) { showsControls.toggle() }
            } label: {
                Label("Controls", systemImage: "slider.horizontal.3")
                    .foregroundStyle(showsControls ? Sky.ink : Sky.ink2)
            }
            .buttonStyle(Pressable())
            .accessibilityValue(showsControls ? "Expanded" : "Collapsed")
            .help(showsControls ? "Hide controls" : state.mode == .drive ? "Show pointer controls" : "Show background controls")
            Spacer()
            Button("Tasks") { open(.history) }.buttonStyle(Pressable())
            Button("Activity") { openSettings(.logs) }.buttonStyle(Pressable())
            Button("Settings") { open(.settings) }.buttonStyle(Pressable())
        }
        .font(Sky.small.weight(.semibold))
        .foregroundStyle(Sky.ink2)
        .padding(.horizontal, Sky.Space.xs + 3)
        .frame(height: 26)
    }

    private func send() {
        let text = state.draft
        state.draft = ""
        state.ask(text)
    }

    private func openSettings(_ pane: SettingsView.Pane) {
        state.settingsPane = pane
        open(.settings)
    }

    // MARK: - What is in the way

    private struct Problem { var text: String; var action: String; var run: () -> Void }

    /// The first thing that keeps Skydrift from working, with its fix.
    private var problem: Problem? {
        if case .unreachable(let why) = state.status { return Problem(text: why, action: "Try again") { state.connect() } }
        if let missing = state.missingKey { return Problem(text: missing, action: "Add key") { openSettings(.models) } }
        if let a = state.account, state.brainChoice == BrainCatalog.chatGPT, !a.signedIn {
            return Problem(text: a.installed ? "Sign in with ChatGPT to use your plan." : "ChatGPT needs the Codex tool.", action: "Set up") { openSettings(.models) }
        }
        if !state.permissions.granted.contains(.accessibility) {
            return Problem(text: "Without Accessibility, OpenSkyDrive clicks nothing.", action: "Allow") { state.permissions.allow(.accessibility) }
        }
        if !state.permissions.granted.contains(.screen) {
            return Problem(text: "Without Screen Recording, OpenSkyDrive sees nothing.", action: "Allow") { state.permissions.allow(.screen) }
        }
        if case .failed(let why) = state.voice.modelState {
            return Problem(text: "Voice model: \(why)", action: "Retry") { state.voice.prepareModels() }
        }
        if let note = state.brainNote { return Problem(text: note, action: "") {} }
        return nil
    }

    private func notice(_ p: Problem) -> some View {
        HStack(spacing: Sky.Space.s) {
            Circle().fill(Sky.warning).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(p.text).font(Sky.body).foregroundStyle(Sky.ink).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if !p.action.isEmpty {
                Button(p.action, action: p.run)
                    .buttonStyle(SkyButton(fill: Sky.live, pill: true))
            }
        }
        .padding(.horizontal, Sky.Space.l)
        .padding(.vertical, Sky.Space.s + 1)
        .onAppear { state.permissions.watch() }
        .onDisappear { state.permissions.unwatch() }
    }

    // MARK: - Where it acts, and with what

    private var strip: some View {
        HStack(spacing: Sky.Space.xs) {
            SkySegments("Cursor", selection: Binding(get: { backgroundWaits ? .background : state.mode }, set: choose),
                        options: [(.drive, "Drive"), (.background, "Background")], compact: true)
                .help(state.mode == .drive ? "Drive uses your pointer. Background works in one app and leaves your pointer to you."
                      : "Background works in one app. Your pointer stays yours.")
            TargetAppPicker(selected: state.targetApp, opening: $pickingApp, choose: { app in
                state.choose(app: app, background: backgroundWaits)
                backgroundWaits = false
            }, dismissed: { backgroundWaits = false })
                .frame(width: 112)
                .help(backgroundWaits ? "Choose an app to work in" : "Where Skydrift acts")
            Spacer(minLength: 0)
            liveVideo
            brain
        }
        .padding(.horizontal, Sky.Space.xs)
        .frame(height: 32)
    }

    private func choose(_ mode: InputMode) {
        guard !state.choose(mode) else { return }
        backgroundWaits = true
        pickingApp = true
    }

    /// Without a key or permission it opens the pane that fixes that.
    private var liveVideo: some View {
        let blocked = state.liveProblem != nil && !state.liveVideo
        return StripButton(symbol: state.liveVideo ? "video.fill" : "video", on: state.liveVideo) {
            blocked ? openSettings(state.savedKeys.contains(AppState.liveKey) ? .system : .models) : state.setLiveVideo(!state.liveVideo)
        }
        .accessibilityLabel("Live video")
        .accessibilityValue(state.liveVideo ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
        .help("Live video: \(state.liveProblem ?? state.liveStatus ?? "1 frame/s to Gemini")")
    }

    private var brain: some View {
        let quota = state.brainChoice == BrainCatalog.chatGPT ? state.account?.quota : nil
        let name = state.brainChoice == BrainCatalog.chatGPT ? state.account?.name ?? state.brainChoice.name : state.brainChoice.name
        return Button { openSettings(.models) } label: {
            HStack(spacing: Sky.Space.xs + 1) {
                Text(name).font(Sky.small).foregroundStyle(Sky.ink2).lineLimit(1)
                if let quota { Text(quota.percent).font(Sky.data).foregroundStyle(Sky.ink).fixedSize() }
            }
            .padding(.horizontal, 6)
            .frame(height: 24)
            .contentShape(Capsule())
        }
        .buttonStyle(Pressable())
        .help(quota.map { ["\($0.percent) of your allowance left", $0.resetText()].compactMap { $0 }.joined(separator: ". ") }
              ?? state.model(for: state.brainChoice))
    }
}

/// A small icon button of the strip.
private struct StripButton: View {
    let symbol: String
    var on = false
    let action: () -> Void
    @State private var hovers = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 12, weight: .medium)).foregroundStyle(on ? Sky.live : Sky.ink2)
                .frame(width: 28, height: 24)
                .background { if on || hovers { Capsule().fill(on ? Sky.selected : Sky.quiet) } }
                .contentShape(Capsule())
        }
        .buttonStyle(Pressable())
        .onHover { hovers = $0 }
    }
}
