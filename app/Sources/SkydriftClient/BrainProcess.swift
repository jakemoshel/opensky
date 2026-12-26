import Darwin
import Foundation
import SkydriftCore

/// Starts the local brain and stops it when the app quits. With the default
/// brain URL the brain gets a free port of its own; with a URL the user typed
/// it is started only when nothing listens there. Every brain we start gets a
/// fresh bearer token, so other local processes cannot drive it. Keys come in as environment variables for the child
/// only; they are never written to disk. Output goes to
/// ~/Library/Logs/Skydrift/brain.log.
public final class BrainProcess {
    public enum Outcome: Equatable {
        case alreadyRunning  // someone else's brain answered; we use it as is
        case started
        case failed(String)  // plain words for the UI
    }

    public private(set) var process: Process?
    /// The brain's stdin. Nothing is ever written to it: when this app dies for
    /// any reason the kernel closes our end, and the brain exits at end of file.
    /// Releasing it stops the brain, so it lives exactly as long as `process`.
    private(set) var lifeline: Pipe?
    public private(set) var spec: String?
    /// Where our brain listens, the token it expects, and the URL setting it was started for.
    private var endpoint: (url: URL, token: String, brainURL: String)?
    public var startTimeout: TimeInterval = 25
    /// Overrides for tests; the app uses the defaults.
    public var install: BrainLaunch.Install? = BrainProcess.readInstall()
    public var bundlePath = Bundle.main.bundlePath
    public var logURL = BrainProcess.defaultLogURL
    let queue = DispatchQueue(label: "dev.skydrift.brain")

    public static var defaultLogURL: URL { logURL(named: "brain.log") }

    /// A file in ~/Library/Logs/Skydrift, which is made when missing.
    public static func logURL(named name: String) -> URL {
        let dir = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/Skydrift")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(name)
    }

    /// ~/Library/Application Support/Skydrift/brain.json, written by `make app`.
    public static var installURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Skydrift/brain.json")
    }

    /// The Python inside the app when it came from the .dmg, else the one `make app` recorded.
    public static func readInstall() -> BrainLaunch.Install? {
        if let bundled = bundledInstall(in: Bundle.main.bundlePath) { return bundled }
        guard let d = try? Data(contentsOf: installURL) else { return nil }
        return try? JSONDecoder().decode(BrainLaunch.Install.self, from: d)
    }

    /// A copy of Skydrift from the .dmg carries its own Python and needs nothing else on the Mac.
    static func bundledInstall(in bundlePath: String) -> BrainLaunch.Install? {
        let python = bundlePath + "/Contents/Resources/python/bin/python3"
        return FileManager.default.isExecutableFile(atPath: python) ? .init(python: python) : nil
    }

    /// The environment for a Python we start. The one inside the app must not write into the
    /// signed app, nor pick up packages the user installed for their own Python.
    static func childEnvironment(python: String) -> [String: String] {
        let env = ProcessInfo.processInfo.environment
        guard python.contains(".app/Contents/Resources/python/") else { return env }
        return env.filter { $0.key != "PYTHONPATH" && $0.key != "PYTHONHOME" }
            .merging(["PYTHONDONTWRITEBYTECODE": "1", "PYTHONNOUSERSITE": "1"]) { _, new in new }
    }

    static var uvCandidates: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/.local/bin/uv", "/opt/homebrew/bin/uv", "/usr/local/bin/uv", home + "/.cargo/bin/uv"]
    }

    public init() {}

    public var running: Bool { process?.isRunning == true }

    /// The URL and token to connect with when our brain serves `brainURL`;
    /// nil when someone else's does. Valid once `ensure` has called back.
    public func connection(for brainURL: String) -> (url: URL, token: String)? {
        guard running, let e = endpoint, e.brainURL == brainURL else { return nil }
        return (e.url, e.token)
    }

    /// True when something accepts TCP connections on host:port.
    public static func listening(host: String, port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr(host == "::1" ? "127.0.0.1" : host)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return r == 0
    }

    /// Make sure a brain answers at `brainURL`. Starts one with `providerSpec`
    /// when the URL is local and nothing listens; restarts our own child when
    /// the spec changed. Calls `done` on the main queue.
    public func ensure(brainURL: String, providerSpec: String, keys: [String: String],
                       done: @escaping (Outcome) -> Void) {
        guard let ep = BrainLaunch.localEndpoint(brainURL) else {
            DispatchQueue.main.async { done(.alreadyRunning) }  // remote brain: not ours to start
            return
        }
        queue.async { [self] in
            if running, spec != providerSpec || endpoint?.brainURL != brainURL { stopNow() }
            if running {
                DispatchQueue.main.async { done(.started) }
                return
            }
            let port = BrainLaunch.launchPort(brainURL: brainURL, port: ep.port)
            if port != 0, Self.listening(host: ep.host, port: port) {
                DispatchQueue.main.async { done(.alreadyRunning) }
                return
            }
            let outcome = start(host: ep.host, port: port, providerSpec: providerSpec, keys: keys, brainURL: brainURL)
            DispatchQueue.main.async { done(outcome) }
        }
    }

    /// `port` 0 lets the system pick; the brain then reports it on stdout.
    func start(host: String, port: Int, providerSpec: String, keys: [String: String], brainURL: String = Skydrift.defaultBrainURL) -> Outcome {
        let cmd: BrainLaunch.Command
        do {
            cmd = try BrainLaunch.command(
                install: install ?? Self.readInstall(), bundlePath: bundlePath, uvCandidates: Self.uvCandidates,
                host: host, port: port, providerSpec: providerSpec,
                exists: { FileManager.default.fileExists(atPath: $0) })
        } catch {
            return .failed(BrainLaunch.notInstalledMessage)
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cmd.executable)
        p.arguments = cmd.arguments
        var env = Self.childEnvironment(python: cmd.executable)
        for (k, v) in keys where !v.isEmpty || k == "SKYDRIFT_APP_PLANNER_CONSENT" { env[k] = v }
        env["PYTHONUNBUFFERED"] = "1"
        let token = BrainLaunch.newToken()
        env[BrainLaunch.tokenVariable] = token
        env[BrainLaunch.exitWithParentVariable] = "1"
        p.environment = env
        let lifeline = Pipe()
        p.standardInput = lifeline
        let log = logURL
        FileManager.default.createFile(atPath: log.path, contents: nil)
        if let h = try? FileHandle(forWritingTo: log) {
            p.standardOutput = h
            p.standardError = h
        }
        do {
            try p.run()
        } catch {
            return .failed("Could not start the brain (\(cmd.executable)): \(error.localizedDescription)")
        }
        process = p
        self.lifeline = lifeline
        spec = providerSpec
        let deadline = Date().addingTimeInterval(startTimeout)
        while Date() < deadline {
            // Stdout goes to the log file, so the READY line is read from there.
            let ready = BrainLaunch.readyPort(in: logHead()) ?? (port != 0 && Self.listening(host: host, port: port) ? port : nil)
            if let ready, p.isRunning, let url = BrainLaunch.sessionURL(host: host, port: ready) {
                endpoint = (url, token, brainURL)
                return .started
            }
            if !p.isRunning { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let tail = logTail()
        if p.isRunning { p.terminate() }
        forget()
        return .failed(BrainLaunch.explain(logTail: tail, port: port))
    }

    /// The start of this launch's log, where the READY line is.
    func logHead(bytes: Int = 16_000) -> String {
        guard let h = try? FileHandle(forReadingFrom: logURL) else { return "" }
        defer { try? h.close() }
        return String(decoding: (try? h.read(upToCount: bytes)) ?? Data(), as: UTF8.self)
    }

    func logTail(bytes: Int = 4000) -> String {
        guard let d = try? Data(contentsOf: logURL) else { return "" }
        return String(decoding: d.suffix(bytes), as: UTF8.self)
    }

    var stopGrace: TimeInterval = 3

    func stopNow() {
        guard let p = process else { return }
        if p.isRunning {
            let exited = DispatchSemaphore(value: 0)
            p.terminationHandler = { _ in exited.signal() }
            if p.isRunning {
                p.terminate()
                if p.isRunning {
                    _ = exited.wait(timeout: .now() + stopGrace)
                }
            }
            if p.isRunning {
                kill(p.processIdentifier, SIGKILL)
                if p.isRunning {
                    _ = exited.wait(timeout: .now() + 0.5)
                }
            }
            p.terminationHandler = nil
        }
        forget()
    }

    private func forget() {
        // `Process` can keep the pipe alive, so close our end instead of only releasing it.
        try? lifeline?.fileHandleForWriting.close()
        lifeline = nil
        process = nil
        spec = nil
        endpoint = nil
    }

    /// Stop the brain we started (no-op for a brain someone else runs).
    public func stop() { queue.sync { stopNow() } }
}
