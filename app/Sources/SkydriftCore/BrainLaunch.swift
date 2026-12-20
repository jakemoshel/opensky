import Foundation

/// Pure logic for starting the local brain from the app: which provider spec,
/// which keys, which command, and what to tell the user when it fails.
/// The process itself lives in SkydriftClient/BrainProcess.swift.
public enum BrainLaunch {
    /// A provider the app offers, with the brain's vendor prefix and key name.
    public struct Provider: Equatable, Sendable {
        public let name: String  // shown in the UI and stored in UserDefaults
        public let vendor: String  // brain spec prefix
        public let keyAccount: String?  // Keychain account = env var name
        public let defaultModel: String
        public let keyHint: String  // where to get a key, plain words
        /// Replays a fixed script without looking at the screen: dry run only.
        public var scripted: Bool { vendor == "fake" }
    }

    /// The mode a session really gets. The Demo model is always a dry run (its
    /// script would click and type blindly), and Drive needs consent.
    public static func effectiveMode(requested: InputMode, provider name: String, driveConsent: Bool) -> InputMode {
        if provider(named: name).scripted { return .dryRun }
        if requested == .drive && !driveConsent { return .background }
        return requested
    }

    public static let providers: [Provider] = [
        Provider(name: "OpenRouter", vendor: "openrouter", keyAccount: "OPENROUTER_API_KEY",
                 defaultModel: "google/gemini-3.1-flash-lite", keyHint: "One key for many models: openrouter.ai/keys"),
        Provider(name: "Vercel AI Gateway", vendor: "vercel-ai-gateway", keyAccount: "AI_GATEWAY_API_KEY",
                 defaultModel: "moonshotai/kimi-k3.1-pro", keyHint: "Create an AI Gateway API key in the Vercel dashboard"),
        Provider(name: "OpenAI", vendor: "openai", keyAccount: "OPENAI_API_KEY",
                 defaultModel: "gpt-6-luna", keyHint: "platform.openai.com/api-keys"),
        Provider(name: "Anthropic", vendor: "anthropic", keyAccount: "ANTHROPIC_API_KEY",
                 defaultModel: "claude-opus-5-5", keyHint: "Get a key at platform.claude.com/settings/keys"),
        Provider(name: "Gemini", vendor: "gemini", keyAccount: "GEMINI_API_KEY",
                 defaultModel: "gemini-3.1-flash-lite", keyHint: "aistudio.google.com/apikey"),
        Provider(name: "Local", vendor: "ollama", keyAccount: nil,
                 defaultModel: "qwen3-vl:2b", keyHint: "Runs on this Mac with Ollama, no key needed"),
        Provider(name: "Demo", vendor: "fake", keyAccount: nil,
                 defaultModel: "demo", keyHint: "A scripted model for a first look: no key, no network"),
    ]

    /// Every Keychain account the brain may read (passed to it as env vars).
    public static var keyAccounts: [String] { providers.compactMap(\.keyAccount) }

    public static func provider(named name: String) -> Provider {
        providers.first { $0.name.lowercased() == name.lowercased() } ?? providers[0]
    }

    /// "OpenRouter" + "google/gemini-3.1-flash-lite" -> "openrouter:google/gemini-3.1-flash-lite".
    public static func spec(provider name: String, model: String) -> String {
        let p = provider(named: name)
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(p.vendor):\(m.isEmpty ? p.defaultModel : m)"
    }

    /// Host and port when the brain URL points at this Mac (the only case the app starts a brain).
    public static func localEndpoint(_ urlString: String) -> (host: String, port: Int)? {
        guard let u = URL(string: urlString), let host = u.host?.lowercased(),
              ["127.0.0.1", "localhost", "::1"].contains(host) else { return nil }
        return (host == "localhost" ? "127.0.0.1" : host, u.port ?? 8765)
    }

    public enum ModelPreferenceScope: Equatable, Sendable {
        case managed, existingLocal, manualLocal, remote

        public var appliesNow: Bool { self == .managed }
    }

    /// An existing listener is only reused when auto-start is using a custom local port.
    /// The default address starts an app-owned process on a free port instead.
    public static func modelPreferenceScope(brainURL: String, autoStart: Bool, reusedExisting: Bool) -> ModelPreferenceScope {
        guard localEndpoint(brainURL) != nil else { return .remote }
        guard autoStart else { return .manualLocal }
        if brainURL != Skydrift.defaultBrainURL && reusedExisting { return .existingLocal }
        return .managed
    }

    /// Child environment variable holding the bearer token the WebSocket upgrade must carry.
    public static let tokenVariable = "SKYDRIFT_TOKEN"

    /// Child environment variable that makes the brain exit when its stdin reaches end of file.
    public static let exitWithParentVariable = "SKYDRIFT_EXIT_WITH_PARENT"

    /// A fresh 32-byte token as 64 hex digits (the system generator is cryptographically secure).
    public static func newToken() -> String {
        (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined()
    }

    /// The port from the brain's `SKYDRIFT_READY port=<N>` line; nil until
    /// that whole line has been written.
    public static func readyPort(in output: String) -> Int? {
        for line in output.split(separator: "\n", omittingEmptySubsequences: false).dropLast() {
            let words = line.split(whereSeparator: \.isWhitespace)
            guard words.first == "SKYDRIFT_READY",
                  let p = words.dropFirst().first(where: { $0.hasPrefix("port=") }).flatMap({ Int($0.dropFirst(5)) }),
                  (1...65535).contains(p) else { continue }
            return p
        }
        return nil
    }

    public static func sessionURL(host: String, port: Int) -> URL? { URL(string: "ws://\(host):\(port)/v1/session") }

    /// The port to pass to a brain we start. The default URL means "ours", so
    /// the system picks a free port; a URL the user typed keeps its own.
    public static func launchPort(brainURL: String, port: Int) -> Int { brainURL == Skydrift.defaultBrainURL ? 0 : port }

    /// Where `make app` / `scripts/install.sh` recorded the brain.
    public struct Install: Codable, Equatable, Sendable {
        public var python: String?
        public var root: String?
        public init(python: String? = nil, root: String? = nil) {
            self.python = python
            self.root = root
        }
    }

    /// A command-line agent that can use Skydrift as its tool, on the plan
    /// the user already pays for.
    public enum Agent: String, CaseIterable, Sendable {
        case claude, codex, antigravity

        public var name: String {
            switch self {
            case .claude: "Claude Code"
            case .codex: "Codex"
            case .antigravity: "Antigravity"
            }
        }

        fileprivate var add: String {
            switch self {
            case .claude: "claude mcp add skydrift --"
            case .codex: "codex mcp add skydrift --"
            case .antigravity: "agy mcp add skydrift"
            }
        }
    }

    /// The Terminal command that adds Skydrift to an agent. `skydrift`
    /// sits next to the recorded Python and is rarely on the PATH.
    public static func mcpCommand(for agent: Agent = .claude, install: Install?) -> String {
        guard let python = install?.python, !python.isEmpty else { return "\(agent.add) skydrift mcp" }
        let tool = URL(fileURLWithPath: python).deletingLastPathComponent().appendingPathComponent("skydrift").path
        // Inside double quotes the shell still reads these four.
        let quoted = tool.replacingOccurrences(of: #"([\\"$`])"#, with: #"\\$1"#, options: .regularExpression)
        return "\(agent.add) \"\(quoted)\" mcp"
    }

    public struct Command: Equatable, Sendable {
        public var executable: String
        public var arguments: [String]
    }

    public enum LaunchError: Error, Equatable {
        case notInstalled
    }

    /// The repo root when the app runs from `<root>/app/build/OpenSkyDiver.app`.
    public static func rootNextTo(bundlePath: String) -> String {
        URL(fileURLWithPath: bundlePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().path
    }

    /// Pick the command: recorded venv Python, then the venv next to the app,
    /// then `uv run` in the repo. `exists` is injected for tests.
    public static func command(install: Install?, bundlePath: String, uvCandidates: [String],
                               host: String, port: Int, providerSpec: String,
                               exists: (String) -> Bool) throws -> Command {
        let serve = ["-m", "skydrift.cli", "serve", "--host", host, "--port", String(port), "--provider", providerSpec]
        let nearRoot = rootNextTo(bundlePath: bundlePath)
        let roots = [install?.root, nearRoot].compactMap { $0 }.filter { exists($0 + "/pyproject.toml") }
        let pythons = [install?.python] + roots.map { $0 + "/.venv/bin/python" }
        if let py = pythons.compactMap({ $0 }).first(where: exists) {
            return Command(executable: py, arguments: serve)
        }
        if let root = roots.first, let uv = uvCandidates.first(where: exists) {
            return Command(executable: uv, arguments: ["run", "--quiet", "--project", root, "python"] + serve)
        }
        throw LaunchError.notInstalled
    }

    public static let notInstalledMessage =
        "OpenSkyDiver could not find its brain. Install it again from the .dmg, or run make app in its folder."

    /// Turn the tail of the brain's log into one plain sentence.
    public static func explain(logTail: String, port: Int) -> String {
        let t = logTail
        if t.contains("No module named") || t.contains("ModuleNotFoundError") {
            return "The brain's Python setup is incomplete. Install OpenSkyDiver again from the .dmg, or run make app in its folder."
        }
        if t.contains("already in use") || t.contains("Address already in use") || t.contains("Errno 48") {
            return "Port \(port) is taken by another program. Quit it, or change the brain URL in Settings."
        }
        if t.contains("must be private") {
            return "The folder ~/.skydrift is shared with other users. Run: chmod 700 ~/.skydrift"
        }
        if t.contains("requires a different Python") || t.contains("SyntaxError") {
            return "The brain needs Python 3.11 or newer. Run: make app"
        }
        let last = t.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
        if let last, !last.isEmpty {
            return "The brain stopped: \(last.prefix(160))"
        }
        return "The brain did not start. See ~/Library/Logs/Skydrift/brain.log"
    }
}
