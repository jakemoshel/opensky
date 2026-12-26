import Darwin
import Foundation
import SkydriftCore

/// Runs the local decision model that `DeciderInstaller` installed, and stops it
/// when the app quits. It never installs or downloads anything, and a server
/// someone else started at that address is used as it is and never stopped.
/// Nothing waits for it: until it answers, the brain uses the built-in rules.
/// It is third-party code that ignores stdin, so unlike the brain it outlives a
/// crash of the app. The next launch then finds it at its address, uses it, and
/// does not stop it on quit. A clean quit does stop it.
/// Output goes to ~/Library/Logs/Skydrift/decider.log.
public final class DeciderProcess: @unchecked Sendable {
    /// The model the app serves. Keep in step with src/skydrift/decider_install.py and the Makefile.
    public static let model = "manjunathshiva/opendecider-nano"
    public static let revision = "1e1f0a7322e446c5ae9bbe840df11680f18a752a"

    public static var defaultExecutable: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".skydrift/decider-venv/bin/opendecider")
    }

    private let executable: URL
    private let logURL: URL
    private let host: String
    private let port: Int
    /// Guards `process`. Every block on it is short, so `stop` never waits long.
    private let queue = DispatchQueue(label: "dev.skydrift.decider")
    private var process: Process?

    /// The app uses the defaults; tests run a stand-in on a port of their own.
    public init(executable: URL = DeciderProcess.defaultExecutable,
                logURL: URL = BrainProcess.logURL(named: "decider.log"),
                server: String = DecisionModel.defaultServer) {
        self.executable = executable
        self.logURL = logURL
        (host, port) = BrainLaunch.localEndpoint(server) ?? ("127.0.0.1", 8000)
    }

    public var installed: Bool { FileManager.default.isExecutableFile(atPath: executable.path) }

    /// True while the server this object started is alive, also while it still loads.
    public var running: Bool { queue.sync { process?.isRunning == true } }

    /// Start the server when it is wanted, installed and nothing listens at its
    /// address yet. When it is not wanted, stop the one this object started.
    public func sync(wanted: Bool) {
        queue.async { [self] in
            guard wanted else { return stopNow(grace: Self.grace) }
            guard process?.isRunning != true, installed, !BrainProcess.listening(host: host, port: port) else { return }
            start()
        }
    }

    /// Stop the server this object started (no-op for one someone else runs).
    public func stop() { queue.sync { stopNow(grace: Self.grace) } }

    /// It holds no state, so it is killed when it needs longer than this to exit.
    private static let grace: TimeInterval = 0.5

    private func start() {
        let p = Process()
        p.executableURL = executable
        p.arguments = ["serve", "--model", Self.model, "--revision", Self.revision, "--host", host, "--port", String(port)]
        var env = ProcessInfo.processInfo.environment
        env["HF_HUB_OFFLINE"] = "1"  // without the model on disk it exits instead of downloading 0.8 GB unasked
        env["PYTHONUNBUFFERED"] = "1"
        // Right-size Metal heaps for large tensors without changing model precision.
        if env["PYTORCH_ALLOC_CONF"] == nil {
            env["PYTORCH_ALLOC_CONF"] = "mps_large_alloc_threshold_mb:10"
        }
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        if let log = try? FileHandle(forWritingTo: logURL) {
            p.standardOutput = log
            p.standardError = log
        }
        do {
            try p.run()
            process = p
        } catch {
            NSLog("Skydrift: could not start the decision model: %@", error.localizedDescription)
        }
    }

    private func stopNow(grace: TimeInterval) {
        guard let p = process else { return }
        process = nil
        guard p.isRunning else { return }
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        if p.isRunning {
            p.terminate()
            if p.isRunning {
                _ = exited.wait(timeout: .now() + grace)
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
}
