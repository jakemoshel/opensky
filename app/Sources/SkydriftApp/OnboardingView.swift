import SkydriftClient
import SkydriftCore
import SwiftUI

/// Three screens: permissions, the two models that run on this Mac, and the
/// plan that does the thinking. Nothing here blocks: you can always go on, and
/// closing the window keeps the progress.
struct OnboardingView: View {
    static let size = CGSize(width: 680, height: 600)
    private static let steps = 3

    @ObservedObject var state: AppState
    let finish: () -> Void

    private var step: Int { min(max(0, state.onboardingStep), Self.steps - 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.l + Sky.Space.xs) {
            StopsLine(step: step, count: Self.steps)
            Group {
                switch step {
                case 0: PermissionsStep(permissions: state.permissions)
                case 1: ModelsStep(state: state, voice: state.voice, installer: state.deciderInstaller)
                default: BrainStep(state: state)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
            if step == 1, state.modelsToDownload {
                Button("Skip for now") { state.onboardingStep = 2 }
                main("Download both") { state.downloadModels() }
            } else if step < Self.steps - 1 {
                main(step == 0 && state.permissions.missing ? "Continue without them" : "Continue") { state.onboardingStep = step + 1 }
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

extension AppState {
    /// Nobody has asked for the models yet, and at least one is not here.
    var modelsToDownload: Bool {
        (voice.modelState == .idle && !voiceOnDisk) || deciderInstaller.state == .missing
    }

    var voiceOnDisk: Bool { !isSample && ParakeetVoiceEngine.onDisk(voice.version) }

    func downloadModels() {
        prepareVoice()
        if !isSample { deciderInstaller.install() }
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
    @ObservedObject var permissions: PermissionsModel

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.l) {
            Heading(title: "Let OpenSky see, hear, and click.", text: "You allow each one once, and you can switch it off at any time in System Settings.")
            HStack(spacing: Sky.Space.m) { ForEach(PermissionsModel.Kind.allCases) { PermissionCard(kind: $0, permissions: permissions) } }
                .fixedSize(horizontal: false, vertical: true)
            if !permissions.granted.contains(.accessibility) || !permissions.granted.contains(.screen) {
                PermissionRescueRow()
                    .padding(.horizontal, Sky.Space.l)
                    .padding(.vertical, Sky.Space.s)
                    .skyCard()
            }
            Text("OpenSky uses your own pointer. Move the mouse to take over, or press Esc twice to stop everything.")
                .font(Sky.small).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { permissions.watch() }
        .onDisappear { permissions.unwatch() }
    }
}

/// What a permission looks like in use, why it is needed, and the button for it.
private struct PermissionCard: View {
    let kind: PermissionsModel.Kind
    @ObservedObject var permissions: PermissionsModel

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.s) {
            PermissionArt(kind: kind)
            Text(kind.rawValue).font(Sky.strong).foregroundStyle(Sky.ink)
            Text(kind.why).font(Sky.small).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Sky.Space.xs)
            PermissionButton(kind: kind, permissions: permissions).frame(minHeight: 26)
        }
        .padding(Sky.Space.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .skyCard()
    }
}

// MARK: - Models

private struct ModelsStep: View {
    @ObservedObject var state: AppState
    @ObservedObject var voice: ParakeetVoiceEngine
    @ObservedObject var installer: DeciderInstaller

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.l) {
            Heading(title: "Two open models run on this Mac.", text: "You download them once. After that they work offline, and what they hear and read stays on this Mac.")
            VStack(spacing: Sky.Space.m) {
                ModelRow(symbol: "waveform", name: "Voice to text", model: "Phonon Nano, by Fermion Research",
                         text: "Turns what you say into words, on this Mac.", size: voiceSize) { voiceState }
                Hairline()
                ModelRow(symbol: "arrow.triangle.branch", name: "Quick decisions", model: "OpenDecider nano",
                         text: "Tells if you are talking to OpenSky, which button you mean, and how risky a step is.",
                         size: "1.6 GB") { deciderState }
            }
            .padding(Sky.Space.l)
            .skyCard()
            Text("Together they take about \(total) of disk space. The second one is a 0.8 GB model and 0.8 GB of software that runs it. You can go on while they download.")
                .font(Sky.small).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true)
        }
        // Already here, or asked for before a relaunch: load it, or go on with it.
        .onAppear { if state.voiceOnDisk { state.prepareVoice() } }
    }

    private var voiceSize: String { "\(Int(AppState.megabytes(voice.version))) MB" }
    private var total: String { ((AppState.megabytes(voice.version) + 1600) / 1000).formatted(.number.precision(.fractionLength(1))) + " GB" }

    @ViewBuilder private var voiceState: some View {
        switch voice.modelState {
        case .idle: EmptyView()
        case .ready: Done("Ready")
        case .downloading, .failed: VoiceModelView(voice: voice)
        }
    }

    @ViewBuilder private var deciderState: some View {
        switch installer.state {
        case .missing: EmptyView()
        case .ready: Done("Ready")
        case .installingTools: working("Getting the software, 1 of 2")
        case .downloadingModel: working("Getting the model, 2 of 2")
        case .failed(let why):
            HStack(spacing: Sky.Space.m) {
                Warning(why)
                Spacer(minLength: 0)
                Button("Retry") { installer.install() }
            }
        }
    }

    private func working(_ text: String) -> some View {
        HStack(spacing: Sky.Space.m) {
            SkyLine(.sweep, color: Sky.live).frame(height: 3)
            Text(text).font(Sky.small).foregroundStyle(Sky.ink2).fixedSize()
        }
        .accessibilityElement(children: .combine)
    }
}

/// One model: its job, its size, and below that how the download goes.
private struct ModelRow<Status: View>: View {
    let symbol: String
    let name: String
    let model: String
    let text: String
    let size: String
    @ViewBuilder let status: Status

    var body: some View {
        HStack(alignment: .top, spacing: Sky.Space.m) {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium)).foregroundStyle(Sky.live)
                .frame(width: 40, height: 40)
                .background { RoundedRectangle(cornerRadius: Sky.Radius.control, style: .continuous).fill(Sky.quiet) }
            VStack(alignment: .leading, spacing: Sky.Space.xs) {
                HStack(alignment: .firstTextBaseline, spacing: Sky.Space.s) {
                    Text(name).font(Sky.strong).foregroundStyle(Sky.ink)
                    Text(model).font(Sky.small).foregroundStyle(Sky.ink2)
                    Spacer(minLength: 0)
                    Text(size).font(Sky.data).foregroundStyle(Sky.ink2)
                }
                Text(text).font(Sky.body).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true)
                status.frame(minHeight: 22)
            }
        }
    }
}

// MARK: - Brain

private struct BrainStep: View {
    @ObservedObject var state: AppState

    private enum Choice { case chatGPT, claude, other }
    private var choice: Choice {
        switch state.brainChoice {
        case BrainCatalog.chatGPT: return .chatGPT
        case BrainCatalog.claude: return .claude
        default: return .other
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.l) {
            Heading(title: "Connect the AI that does the thinking.", text: "While it works, OpenSky sends it your request and pictures of your screen.")
            HStack(spacing: Sky.Space.m) {
                ChoiceCard(title: "ChatGPT", text: "Sign in with your Plus or Pro plan", selected: choice == .chatGPT) {
                    state.select(brain: BrainCatalog.chatGPT)
                }
                ChoiceCard(title: "Claude", text: "Use the API credits in your Max, Ultra, or Team plan", selected: choice == .claude) {
                    state.select(brain: BrainCatalog.claude)
                }
                ChoiceCard(title: "API key or local", text: "Gemini, OpenAI, and others, or Ollama on this Mac", selected: choice == .other) {
                    if choice != .other { state.select(brain: BrainCatalog.choice(id: "gemini")) }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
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
            Text("When you are done, press \(state.shortcut.text) and say “scroll down”.").font(Sky.small).foregroundStyle(Sky.ink2)
        }
    }
}

private struct ChoiceCard: View {
    let title: String
    let text: String
    let selected: Bool
    let choose: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: choose) {
            VStack(alignment: .leading, spacing: Sky.Space.xs) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(Sky.strong).foregroundStyle(Sky.ink)
                    Spacer(minLength: 0)
                    Image(systemName: "checkmark").font(Sky.strong).foregroundStyle(Sky.live).opacity(selected ? 1 : 0)
                }
                Text(text).font(Sky.small).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
            .padding(Sky.Space.m)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background { RoundedRectangle(cornerRadius: Sky.Radius.panel, style: .continuous).fill(selected ? Sky.selected : Sky.raised) }
            .overlay {
                RoundedRectangle(cornerRadius: Sky.Radius.panel, style: .continuous)
                    .strokeBorder(selected ? Sky.live : Sky.hairline(increasedContrast: contrast == .increased), lineWidth: selected ? Sky.lineWidth : 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(Pressable())
        .animation(reduceMotion ? nil : Sky.Motion.control, value: selected)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
