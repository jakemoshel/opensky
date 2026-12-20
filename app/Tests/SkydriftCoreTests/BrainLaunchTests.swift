import Testing
@testable import SkydriftCore

@Suite struct BrainLaunchTests {
    @Test func modelPreferenceRespectsBrainOwnership() {
        let own = Skydrift.defaultBrainURL
        let custom = "ws://127.0.0.1:8766/v1/session"
        let remote = "wss://brain.example/v1/session"
        #expect(BrainLaunch.modelPreferenceScope(brainURL: own, autoStart: true, reusedExisting: true) == .managed)
        #expect(BrainLaunch.modelPreferenceScope(brainURL: custom, autoStart: true, reusedExisting: false).appliesNow)
        #expect(BrainLaunch.modelPreferenceScope(brainURL: custom, autoStart: true, reusedExisting: true) == .existingLocal)
        #expect(BrainLaunch.modelPreferenceScope(brainURL: own, autoStart: false, reusedExisting: false) == .manualLocal)
        #expect(BrainLaunch.modelPreferenceScope(brainURL: remote, autoStart: true, reusedExisting: false) == .remote)
    }

    @Test func providerSpecUsesModelOrDefault() {
        #expect(BrainLaunch.spec(provider: "Vercel AI Gateway", model: "") == "vercel-ai-gateway:moonshotai/kimi-k3.1-pro")
        #expect(BrainLaunch.spec(provider: "OpenRouter", model: "google/gemini-3.1-flash-lite") == "openrouter:google/gemini-3.1-flash-lite")
        #expect(BrainLaunch.spec(provider: "Anthropic", model: "  ") == "anthropic:claude-opus-5-5")
        #expect(BrainLaunch.spec(provider: "Local", model: "llava") == "ollama:llava")
        #expect(BrainLaunch.spec(provider: "Local", model: "") == "ollama:qwen3-vl:2b")
        #expect(BrainLaunch.spec(provider: "Demo", model: "") == "fake:demo")
        #expect(BrainLaunch.spec(provider: "openai", model: "gpt-6-luna") == "openai:gpt-6-luna")
        #expect(BrainLaunch.keyAccounts == ["OPENROUTER_API_KEY", "AI_GATEWAY_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY"])
        #expect(BrainLaunch.provider(named: "Demo").keyAccount == nil)
    }

    @Test func eachAgentGetsItsOwnCommand() {
        let install = BrainLaunch.Install(python: "/a b/.venv/bin/python")
        func command(_ agent: BrainLaunch.Agent) -> String { BrainLaunch.mcpCommand(for: agent, install: install) }
        #expect(command(.claude) == #"claude mcp add skydrift -- "/a b/.venv/bin/skydrift" mcp"#)
        #expect(command(.codex) == #"codex mcp add skydrift -- "/a b/.venv/bin/skydrift" mcp"#)
        #expect(command(.antigravity) == #"agy mcp add skydrift "/a b/.venv/bin/skydrift" mcp"#)
    }

    @Test func mcpCommandUsesTheToolNextToPython() {
        func command(_ python: String?) -> String { BrainLaunch.mcpCommand(install: .init(python: python)) }
        #expect(command("/My Apps/sky/.venv/bin/python") == #"claude mcp add skydrift -- "/My Apps/sky/.venv/bin/skydrift" mcp"#)
        #expect(command(#"/a"b$(id)`c\d/bin/python"#) == #"claude mcp add skydrift -- "/a\"b\$(id)\`c\\d/bin/skydrift" mcp"#)
        let plain = "claude mcp add skydrift -- skydrift mcp"
        #expect(command(nil) == plain && command("") == plain && BrainLaunch.mcpCommand(install: nil) == plain)
    }

    @Test func demoModelAlwaysGetsADryRun() {
        // Demo picked with Drive allowed: the scripted click and typing must stay a dry run.
        for requested in InputMode.allCases {
            for consent in [false, true] {
                #expect(BrainLaunch.effectiveMode(requested: requested, provider: "Demo", driveConsent: consent) == .dryRun)
            }
        }
        #expect(BrainLaunch.provider(named: "Demo").scripted)
        #expect(BrainLaunch.providers.filter(\.scripted).map(\.name) == ["Demo"])
        // Real models keep the requested mode; Drive still needs consent.
        #expect(BrainLaunch.effectiveMode(requested: .drive, provider: "OpenAI", driveConsent: true) == .drive)
        #expect(BrainLaunch.effectiveMode(requested: .drive, provider: "OpenAI", driveConsent: false) == .background)
        #expect(BrainLaunch.effectiveMode(requested: .background, provider: "Local", driveConsent: false) == .background)
        #expect(BrainLaunch.effectiveMode(requested: .dryRun, provider: "Gemini", driveConsent: true) == .dryRun)
    }

    @Test func onlyLocalURLsAreStarted() {
        let a = BrainLaunch.localEndpoint("ws://127.0.0.1:8765/v1/session")
        #expect(a?.host == "127.0.0.1" && a?.port == 8765)
        let b = BrainLaunch.localEndpoint("ws://localhost:9000/v1/session")
        #expect(b?.host == "127.0.0.1" && b?.port == 9000)
        #expect(BrainLaunch.localEndpoint("ws://localhost/v1/session")!.port == 8765)
        #expect(BrainLaunch.localEndpoint("wss://brain.example.com/v1/session") == nil)
        #expect(BrainLaunch.localEndpoint("not a url") == nil)
    }

    let app = "/src/skydrift/app/build/OpenSkyDiver.app"

    func command(_ install: BrainLaunch.Install?, files: Set<String>) throws -> BrainLaunch.Command {
        try BrainLaunch.command(install: install, bundlePath: app, uvCandidates: ["/u/.local/bin/uv", "/opt/homebrew/bin/uv"],
                                host: "127.0.0.1", port: 8765, providerSpec: "fake:demo", exists: { files.contains($0) })
    }

    @Test func prefersRecordedVenvThenVenvNextToTheApp() throws {
        #expect(BrainLaunch.rootNextTo(bundlePath: app) == "/src/skydrift")
        let recorded = try command(.init(python: "/x/.venv/bin/python", root: "/x"), files: ["/x/.venv/bin/python", "/x/pyproject.toml"])
        #expect(recorded.executable == "/x/.venv/bin/python")
        #expect(recorded.arguments == ["-m", "skydrift.cli", "serve", "--host", "127.0.0.1", "--port", "8765", "--provider", "fake:demo"])
        let near = try command(nil, files: ["/src/skydrift/pyproject.toml", "/src/skydrift/.venv/bin/python"])
        #expect(near.executable == "/src/skydrift/.venv/bin/python")
    }

    @Test func fallsBackToUvThenExplains() throws {
        let uv = try command(nil, files: ["/src/skydrift/pyproject.toml", "/opt/homebrew/bin/uv"])
        #expect(uv.executable == "/opt/homebrew/bin/uv")
        #expect(Array(uv.arguments.prefix(5)) == ["run", "--quiet", "--project", "/src/skydrift", "python"])
        #expect(throws: BrainLaunch.LaunchError.notInstalled) { try command(nil, files: ["/opt/homebrew/bin/uv"]) }
        #expect(throws: BrainLaunch.LaunchError.notInstalled) { try command(.init(python: "/gone/python"), files: []) }
    }

    @Test func explainsCommonFailuresInPlainWords() {
        #expect(BrainLaunch.explain(logTail: "ModuleNotFoundError: No module named 'websockets'", port: 8765).contains("make app"))
        #expect(BrainLaunch.explain(logTail: "error: port 8765 is already in use.", port: 8765).hasPrefix("Port 8765 is taken"))
        #expect(BrainLaunch.explain(logTail: "PermissionError: ~/.skydrift must be private (0700)", port: 1).contains("chmod 700"))
        #expect(BrainLaunch.explain(logTail: "boom\nValueError: bad provider\n\n", port: 1) == "The brain stopped: ValueError: bad provider")
        #expect(BrainLaunch.explain(logTail: "", port: 1).contains("brain.log"))
    }
}
