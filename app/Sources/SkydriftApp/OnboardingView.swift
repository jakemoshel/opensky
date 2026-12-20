import SkydriftClient
import SkydriftCore
import SwiftUI

/// First-run setup for macOS permissions and the model connection.
struct OnboardingView: View {
    static let size = CGSize(width: 600, height: 556)
    private static let steps = 2

    @ObservedObject var state: AppState
    let finish: () -> Void

    private var step: Int { min(max(0, state.onboardingStep), Self.steps - 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) {
            HStack {
                Text(step == 0 ? "Set up access" : "Set up models")
                    .font(.system(size: 21, weight: .semibold)).foregroundStyle(Sky.ink)
                Spacer()
                Text("\(step + 1) / \(Self.steps)").font(Sky.data).foregroundStyle(Sky.ink2)
            }
            ProgressView(value: Double(step + 1), total: Double(Self.steps)).tint(Sky.live)
            ScrollView {
                Group {
                    switch step {
                    case 0: PermissionsStep(state: state)
                    default: BrainStep(state: state)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            Hairline()
            buttons
                .padding(.horizontal, Sky.Space.xl)
        }
        .padding(.vertical, Sky.Space.l)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Sky.panel)
        .buttonStyle(SkyButton())
        .onAppear(perform: entered)
        .onChange(of: step) { _, _ in entered() }
    }

    private var buttons: some View {
        HStack(spacing: Sky.Space.s) {
            if step > 0 { Button("Back") { state.onboardingStep = step - 1 }}
            if step == 0 {
                let count = state.permissions.granted.count
                Label("\(count) of \(PermissionsModel.Kind.allCases.count) allowed",
                      systemImage: state.permissions.missing ? "lock.shield" : "checkmark.circle.fill")
                    .font(Sky.body).foregroundStyle(Sky.live)
            }
            Spacer()
            if step == 0 {
                main("Continue") { state.onboardingStep = 1 }
            } else {
                main("Get started") {
                    state.onboarded = true
                    state.onboardingStep = 0
                    finish()
                }
            }
        }
    }

    private func main(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Sky.Space.s) {
                Text(title)
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(SkyButton(fill: Sky.live, pill: true))
        .keyboardShortcut(.defaultAction)
    }

    /// The brain answers the ChatGPT sign-in check, so it runs before that screen shows.
    private func entered() {
        guard step > 0 else { return }
        if state.status == .connected { state.refreshAccount() } else if state.status == .off { state.connect() }
    }
}

// MARK: - Permissions

private struct PermissionsStep: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) {
            Text(state.permissions.missing
                 ? "Choose Allow, then turn on OpenSkyDiver in macOS if prompted. You can change access later in Settings."
                 : "All permissions are on. You can change them in System Settings under Privacy & Security.")
                .font(Sky.body).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: Sky.Space.s) {
                ForEach(PermissionsModel.Kind.allCases) { kind in
                    PermissionRow(kind: kind, permissions: state.permissions)
                    if kind != PermissionsModel.Kind.allCases.last { Hairline() }
                }
                if PermissionsModel.canRelaunch && (!state.permissions.granted.contains(.accessibility) || !state.permissions.granted.contains(.screen)) {
                    Hairline()
                    DisclosureGroup("Can’t find the app or still waiting for access?") {
                        PermissionRescueRow().padding(.top, Sky.Space.s)
                    }
                    .font(Sky.body)
                }
            }
            .padding(Sky.Space.m)
            .skyCard()
            if state.voice.modelState == .idle, !state.voiceOnDisk {
                SettingRow(title: "Voice input", note: "Optional. Download speech recognition to speak instead of typing.") {
                    Button("Download") { state.prepareVoice() }
                }
                .padding(Sky.Space.m)
                .skyCard()
            }
            VoiceModelView(voice: state.voice)
        }
        .onAppear { state.permissions.watch() }
        .onDisappear { state.permissions.unwatch() }
    }
}

// MARK: - Brain

private struct BrainStep: View {
    @ObservedObject var state: AppState

    private enum Choice: Hashable { case local, chatGPT, claude, other }
    private var choice: Choice {
        switch state.brainChoice {
        case BrainCatalog.local: return .local
        case BrainCatalog.chatGPT: return .chatGPT
        case BrainCatalog.claude: return .claude
        default: return .other
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) {
            Text("Kinglet handles local screen decisions when its server is running. An optional backup can receive requests and screenshots when local actions need help.")
                .font(Sky.body).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true)
            SkySegments("Cloud backup", selection: Binding(get: { choice }, set: select),
                        options: [(.local, "Off"), (.chatGPT, "Codex"), (.claude, "Claude API"), (.other, "Other")])
            if choice != .local {
                backupSetup
            }
            Label {
                RowLabel(title: "Try “Open Calculator”",
                         note: "Open the menu bar panel to type, or use \(state.shortcut.text) to speak. Press Esc twice to stop.")
            } icon: {
                Image(systemName: "viewfinder")
                    .foregroundStyle(Sky.live).frame(width: 24)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Sky.Space.m)
            .skyCard()
        }
    }

    private var backupSetup: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) {
            switch choice {
            case .local: EmptyView()
            case .chatGPT: ChatGPTSetup(state: state)
            case .claude: ClaudeSetup(state: state)
            case .other:
                SettingRow(title: "Service") {
                    SkyMenu("Service", selection: Binding(get: { state.brainID }, set: { state.select(brain: BrainCatalog.choice(id: $0)) }),
                            options: BrainCatalog.others.filter { $0 != BrainCatalog.claude && $0 != BrainCatalog.local }.map { ($0.id, $0.name) })
                }
                BrainSetup(state: state, brain: state.brainChoice)
            }
        }
        .padding(Sky.Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .skyCard()
    }

    private func select(_ choice: Choice) {
        switch choice {
        case .local: state.select(brain: BrainCatalog.local)
        case .chatGPT: state.select(brain: BrainCatalog.chatGPT)
        case .claude: state.select(brain: BrainCatalog.claude)
        case .other:
            if self.choice != .other { state.select(brain: BrainCatalog.choice(id: "openai")) }
        }
    }
}
