import SkydriftClient
import SkydriftCore
import SwiftUI

/// First-run setup for macOS permissions and the model connection.
struct OnboardingView: View {
    static let size = CGSize(width: 600, height: 518)
    private static let steps = 2

    @ObservedObject var state: AppState
    let finish: () -> Void

    private var step: Int { min(max(0, state.onboardingStep), Self.steps - 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.l + Sky.Space.xs) {
            VStack(alignment: .leading, spacing: Sky.Space.m) {
                HStack {
                    Image(nsImage: StatusIcon.image(.on)).foregroundStyle(Sky.live).accessibilityHidden(true)
                    Text("Set up OpenSkyDrive").font(Sky.strong).foregroundStyle(Sky.ink)
                    Spacer()
                    Text("Step \(step + 1) of \(Self.steps)").font(Sky.data).foregroundStyle(Sky.ink2)
                }
                StopsLine(step: step, count: Self.steps).accessibilityHidden(true)
            }
            .padding(Sky.Space.m)
            .skyCard()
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
        }
        .padding(Sky.Space.xl)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Sky.panel)
        .buttonStyle(SkyButton())
        .onAppear(perform: entered)
        .onChange(of: step) { _, _ in entered() }
    }

    private var buttons: some View {
        HStack(spacing: Sky.Space.s) {
            if step > 0 { Button("Back") { state.onboardingStep = step - 1 }}
            Spacer()
            if step == 0 {
                main("Continue") { state.onboardingStep = 1 }
            } else {
                main("Finish") {
                    state.onboarded = true
                    state.onboardingStep = 0
                    finish()
                }
            }
        }
    }

    private func main(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(SkyButton(fill: Sky.live)).keyboardShortcut(.defaultAction)
    }

    /// The brain answers the ChatGPT sign-in check, so it runs before that screen shows.
    private func entered() {
        guard step > 0 else { return }
        if state.status == .connected { state.refreshAccount() } else if state.status == .off { state.connect() }
    }
}

/// The Line across the top with one stop per screen: lit behind you, dots ahead.
private struct StopsLine: View {
    let step: Int
    let count: Int

    var body: some View {
        GeometryReader { area in
            let dot: CGFloat = 7
            SkyLine(.progress(Double(step) / Double(count - 1)), color: Sky.live)
                .frame(height: 3)
                .frame(maxHeight: .infinity)
            ForEach(0..<count, id: \.self) { i in
                Circle().fill(i <= step ? Sky.live : Sky.panel)
                    .overlay { if i > step { Circle().strokeBorder(Sky.wave, lineWidth: Sky.lineWidth) } }
                    .frame(width: dot, height: dot)
                    .padding(3)
                    .background(Sky.panel)
                    .position(x: dot / 2 + (area.size.width - dot) * CGFloat(i) / CGFloat(count - 1), y: area.size.height / 2)
            }
        }
        .frame(height: Sky.Space.m)
        .accessibilityElement()
        .accessibilityLabel("Step \(step + 1) of \(count)")
    }
}

/// A heading with one line under it.
private struct Heading: View {
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.xs) {
            Text(title).font(Sky.title).foregroundStyle(Sky.ink).accessibilityAddTraits(.isHeader)
            Text(text).font(Sky.body).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Permissions

private struct PermissionsStep: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) {
            Heading(title: "Get help right on your screen",
                    text: "OpenSkyDrive can point to things, answer questions, and act on your request.")
            VStack(spacing: Sky.Space.s) {
                ForEach(PermissionsModel.Kind.allCases) { kind in
                    PermissionRow(kind: kind, permissions: state.permissions)
                    if kind != PermissionsModel.Kind.allCases.last { Hairline() }
                }
                if !state.permissions.granted.contains(.accessibility) || !state.permissions.granted.contains(.screen) {
                    Hairline()
                    PermissionRescueRow()
                }
            }
            .padding(Sky.Space.m)
            .skyCard()
            if state.voice.modelState == .idle, !state.voiceOnDisk {
                SettingRow(title: "Voice input", note: "Download speech recognition for this Mac.") {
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

    private enum Choice: Hashable { case chatGPT, claude, other }
    private var choice: Choice {
        switch state.brainChoice {
        case BrainCatalog.chatGPT: return .chatGPT
        case BrainCatalog.claude: return .claude
        default: return .other
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) {
            Heading(title: "Connect a model",
                    text: "OpenSkyDrive can send your request and screen images to the model you choose.")
            SkySegments("Model connection", selection: Binding(get: { choice }, set: select),
                        options: [(.chatGPT, "ChatGPT"), (.claude, "Claude"), (.other, "API key or local")])
            VStack(alignment: .leading, spacing: Sky.Space.m) {
                switch choice {
                case .chatGPT: ChatGPTSetup(state: state)
                case .claude: ClaudeSetup(state: state)
                case .other:
                    SettingRow(title: "Service") {
                        SkyMenu("Service", selection: Binding(get: { state.brainID }, set: { state.select(brain: BrainCatalog.choice(id: $0)) }),
                                options: BrainCatalog.others.filter { $0 != BrainCatalog.claude }.map { ($0.id, $0.name) })
                    }
                    BrainSetup(state: state, brain: state.brainChoice)
                }
            }
            .padding(Sky.Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)
            .skyCard()
            Label {
                RowLabel(title: "Try “Circle the search button”",
                         note: "Open the menu bar panel to type, or use \(state.shortcut.text) to speak.")
            } icon: {
                Image(systemName: "viewfinder")
                    .foregroundStyle(Sky.live).frame(width: 24)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Sky.Space.m)
            .skyCard()
        }
    }

    private func select(_ choice: Choice) {
        switch choice {
        case .chatGPT: state.select(brain: BrainCatalog.chatGPT)
        case .claude: state.select(brain: BrainCatalog.claude)
        case .other:
            if self.choice != .other { state.select(brain: BrainCatalog.choice(id: "gemini")) }
        }
    }
}
