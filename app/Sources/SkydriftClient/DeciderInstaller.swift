import Combine
import Foundation
import SkydriftCore

/// Installs the local decision model when the user asks for it, with
/// the brain's Python (src/skydrift/decider_install.py). `DeciderProcess` runs it.
/// Output goes to ~/Library/Logs/Skydrift/decider-install.log.
@MainActor
public final class DeciderInstaller: ObservableObject {
    public enum State: Equatable, Sendable {
        case missing
        /// First the software that runs the model, then the model.
        case installingTools, downloadingModel
        case ready
        case failed(String)
    }

    @Published public private(set) var state: State
    public var onReady: () -> Void = {}

    private let python: () -> String?
    private let venv: URL
    private let logURL: URL
    private var process: Process?

    /// The app uses the defaults; tests pass a stand-in for Python and folders of their own.
    public init(python: @escaping () -> String? = { BrainProcess.readInstall()?.python },
                venv: URL = DeciderProcess.defaultExecutable.deletingLastPathComponent().deletingLastPathComponent(),
                weights: URL = DeciderInstaller.defaultWeights,
                logURL: URL = BrainProcess.logURL(named: "decider-install.log")) {
        (self.python, self.venv, self.logURL) = (python, venv, logURL)
        // The venv's Python is a link, which breaks when the app it points into moves away.
        let tools = ["bin/opendecider", "bin/python"].allSatisfy { FileManager.default.isExecutableFile(atPath: venv.appendingPathComponent($0).path) }
        // The weights are linked into place only once all of them are there.
        let there = tools && FileManager.default.fileExists(atPath: weights.path)
        state = there ? .ready : .missing
    }

    /// Where Hugging Face's tools keep the model.
    nonisolated public static var defaultWeights: URL {
        let folder = "models--" + DeciderProcess.model.replacingOccurrences(of: "/", with: "--")
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub/\(folder)/snapshots/\(DeciderProcess.revision)/model.safetensors")
    }

    public var installing: Bool { state == .installingTools || state == .downloadingModel }

    /// Returns at once. Calling it again after a failure continues where it stopped.
    public func install() {
        guard !installing, state != .ready else { return }
        guard let python = python(), FileManager.default.isExecutableFile(atPath: python) else {
            state = .failed("OpenSkyDiver is incomplete. Install it again.")
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-m", "skydrift.decider_install"]
        var env = BrainProcess.childEnvironment(python: python)
        // An app opened from Finder does not get the PATH of your shell, so uv and Python would not be found.
        let folders = BrainProcess.uvCandidates.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path }
        env["PATH"] = (folders + [env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"]).joined(separator: ":")
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        if let log = try? FileHandle(forWritingTo: logURL) {
            p.standardOutput = log
            p.standardError = log
        }
        p.terminationHandler = { [weak self] done in
            let ok = done.terminationStatus == 0
            Task { @MainActor in self?.finished(done, ok: ok) }
        }
        do {
            try p.run()
        } catch {
            state = .failed("It could not start: \(error.localizedDescription)")
            return
        }
        process = p
        state = .installingTools
        Task { [weak self] in
            while let self, self.process === p {
                if self.toolsReady, self.state == .installingTools { self.state = .downloadingModel }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// Quitting the app stops an install; the next one continues it.
    public func stop() {
        guard let p = process else { return }
        process = nil
        if p.isRunning { p.terminate() }
    }

    /// The installer writes this marker after the software is complete.
    private var toolsReady: Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: venv.path))?.contains { $0.hasPrefix(".opendecider-") } == true
    }

    private func finished(_ p: Process, ok: Bool) {
        guard process === p else { return }
        process = nil
        state = ok ? .ready : .failed("The download stopped. Check your internet connection and disk space, then try again.")
        if ok { onReady() }
    }
}
