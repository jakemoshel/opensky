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
            .padding(.horizontal, Sky.Space.xl)
            ProgressView(value: Double(step + 1), total: Double(Self.steps))
                .tint(Sky.live)
                .padding(.horizontal, Sky.Space.xl)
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
                    guard state.plannerReady else { return }
                    state.onboarded = true
                    state.onboardingStep = 0
                    finish()
                }
                .disabled(!state.plannerReady)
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
                 ? "Choose Allow to ask macOS for access. If a row says Open Settings, turn on OpenSkyDiver there."
                 : "All permissions are on. You can change them in System Settings under Privacy & Security.")
                .font(Sky.body).foregroundStyle(Sky.ink2).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: Sky.Space.s) {
                ForEach(PermissionsModel.Kind.allCases) { kind in
                    PermissionRow(kind: kind, permissions: state.permissions)
                    if kind != PermissionsModel.Kind.allCases.last { Hairline() }
                }
                if PermissionsModel.canRelaunch && (!state.permissions.granted.contains(.accessibility) || !state.permissions.granted.contains(.screen)) {
                    Hairline()
                    DisclosureGroup("Add the app or recheck permissions") {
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

    var body: some View {
        VStack(alignment: .leading, spacing: Sky.Space.m) {
            PlannerSetup(state: state)
        }
        .padding(.horizontal, Sky.Space.xl)
    }
}

struct PlannerSetup: View {
    @ObservedObject var state: AppState
    var canDisconnect = false
    @State private var model = ""
    @State private var confirmCheck = false
    @State private var confirmPlanner = false

    var body: some View {
        SettingRow(title: "Cloud planner", note: "General requests and requests with multiple steps require cloud setup.") {
            SkyMenu("Cloud planner", selection: Binding(get: { state.brainID }, set: { id in
                guard let choice = BrainCatalog.planners.first(where: { $0.id == id }) else { return }
                state.select(brain: choice)
            }), options: [("", "Choose a provider")] + BrainCatalog.planners.map { ($0.id, $0.name) })
        }
        if state.selectedPlanner != nil {
            if state.brainChoice == BrainCatalog.chatGPT {
                Hairline()
                ChatGPTSetup(state: state)
                if let models = state.account?.models, !models.isEmpty {
                    SettingRow(title: "Model") {
                        SkyMenu("Model", selection: Binding(get: { state.model(for: state.brainChoice) },
                            set: { state.pick(model: $0, for: state.brainChoice) }), options: models.map { ($0, $0) })
                    }
                }
            } else {
                Hairline()
                BrainSetup(state: state, brain: state.brainChoice)
                SettingRow(title: "Model") {
                    TextField("Model", text: $model, prompt: Text(state.model(for: state.brainChoice)))
                        .onSubmit { state.pick(model: model, for: state.brainChoice) }
                        .skyField()
                        .frame(width: 220)
                }
            }
        }
        Hairline()
        SettingRow(title: state.plannerStatusText) {
            if state.selectedPlanner != nil && !state.hasPlannerConsent {
                Button("Finish setup") { confirmPlanner = true }
            } else {
                Button(state.plannerStatus == "checking" ? "Checking…" : "Check status") {
                    if state.status != .connected { state.connect() }
                    else if state.brainChoice == BrainCatalog.chatGPT { state.refreshAccount() }
                    else if state.missingKey == nil, state.selectedPlanner != nil {
                        confirmCheck = true
                    }
                }
                .disabled(state.plannerStatus == "checking" || state.selectedPlanner == nil)
            }
        }
        .alert("Enable cloud planner?", isPresented: $confirmPlanner) {
            Button("Enable cloud planner") { state.setPlannerConsent(true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Planning and final review each send a screenshot of the entire active display to \(state.brainChoice.name). Planning can also send relevant accessibility context and selected text. Raw speech stays on this Mac.")
        }
        .confirmationDialog("Verify cloud planner?", isPresented: $confirmCheck) {
            Button("Send test request") {
                guard state.hasPlannerConsent, state.missingKey == nil, let session = state.session else { return }
                state.plannerStatus = "checking"
                session.verifyCloudPlanner()
            }
        } message: {
            Text("Send a fixed prompt and a synthetic red square to the chosen provider. No screen or task data is included. Your provider may charge for it.")
        }
        if canDisconnect && state.hasPlannerConsent {
            SettingRow(title: "Cloud access") {
                Button("Turn off planner") { state.setPlannerConsent(false) }
            }
        }
    }
}
