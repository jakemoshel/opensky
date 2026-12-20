import Foundation
import Testing
@testable import SkydriftClient

/// Installing the local decision model. A shell script stands in for Python.
@MainActor @Suite(.serialized) struct DeciderInstallerTests {
    private let folder: URL
    private var venv: URL { folder.appendingPathComponent("venv") }
    private var weights: URL { folder.appendingPathComponent("model.safetensors") }

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("installer-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func installer(_ script: String = "exit 0", python: String? = nil) throws -> DeciderInstaller {
        let stand = folder.appendingPathComponent("python")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: stand)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stand.path)
        let python = python ?? stand.path
        return DeciderInstaller(python: { python }, venv: venv, weights: weights, logURL: folder.appendingPathComponent("log"))
    }

    private func eventually(_ what: () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if what() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    @Test func itGoesThroughBothDownloadsAndThenSaysSo() async throws {
        let i = try installer("""
        echo "$@"; mkdir -p '\(venv.path)'; touch '\(venv.path)/.opendecider-1'
        while [ ! -e '\(folder.path)/go' ]; do /bin/sleep 0.05; done
        """)
        var told = 0
        i.onReady = { told += 1 }
        #expect(i.state == .missing)
        i.install()
        i.install()  // a second click changes nothing
        #expect(i.installing)
        #expect(await eventually { i.state == .downloadingModel })
        try Data().write(to: folder.appendingPathComponent("go"))
        #expect(await eventually { i.state == .ready })
        #expect(told == 1)
        let log = try String(contentsOf: folder.appendingPathComponent("log"), encoding: .utf8)
        #expect(log == "-m skydrift.decider_install\n")
    }

    @Test func aFailureCanBeTriedAgain() async throws {
        let i = try installer("[ -e '\(folder.path)/online' ]")
        i.install()
        #expect(await eventually { if case .failed = i.state { true } else { false } })
        try Data().write(to: folder.appendingPathComponent("online"))
        i.install()
        #expect(await eventually { i.state == .ready })
    }

    @Test func withoutPythonItSaysWhatToDo() throws {
        let i = try installer(python: "/nowhere")
        i.install()
        guard case .failed(let why) = i.state else { return #expect(Bool(false)) }
        #expect(why.contains("Install it again"))
    }

    /// The program alone is not enough: an interrupted install has no weights.
    @Test func itIsReadyOnlyWithTheProgramAndTheWeights() throws {
        let bin = venv.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["opendecider", "python"] {
            let tool = bin.appendingPathComponent(name)
            try Data().write(to: tool)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        }
        #expect(try installer().state == .missing)
        try Data().write(to: weights)
        #expect(try installer().state == .ready)
        try FileManager.default.removeItem(at: bin.appendingPathComponent("python"))
        #expect(try installer().state == .missing)
    }

    /// The copy from the .dmg carries its own Python, and must not be written to.
    @Test func theAppFindsThePythonInsideIt() throws {
        let app = folder.appendingPathComponent("OpenSkyDiver.app"), bin = app.appendingPathComponent("Contents/Resources/python/bin")
        #expect(BrainProcess.bundledInstall(in: app.path) == nil)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let python = bin.appendingPathComponent("python3")
        try Data().write(to: python)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        #expect(BrainProcess.bundledInstall(in: app.path)?.python == python.path)
        #expect(BrainProcess.childEnvironment(python: python.path)["PYTHONDONTWRITEBYTECODE"] == "1")
        #expect(BrainProcess.childEnvironment(python: "/usr/bin/python3")["PYTHONNOUSERSITE"] == nil)
    }
}
