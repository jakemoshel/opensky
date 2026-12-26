import Foundation
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

/// Starting the local brain the way OpenSkyDiver.app does. The live test needs the
/// repo's .venv (`make app` or `scripts/install.sh --brain`) and is skipped
/// without it. It binds 127.0.0.1 only, uses the scripted demo model and no keys.
@Suite(.serialized) struct BrainProcessTests {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().path
    static let venvPython = root + "/.venv/bin/python"
    static var hasVenv: Bool { FileManager.default.isExecutableFile(atPath: venvPython) }

    func scratchLog(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("skydrift-test-\(name)-\(UUID().uuidString).log")
    }

    func freePort() -> Int {
        for _ in 0..<20 {
            let p = Int.random(in: 20000...40000)
            if !BrainProcess.listening(host: "127.0.0.1", port: p) { return p }
        }
        return 28765
    }

    @Test func notInstalledSaysWhatToRun() {
        let b = BrainProcess()
        b.install = BrainLaunch.Install(python: "/nonexistent/python", root: "/nonexistent")
        b.bundlePath = "/nonexistent/app/build/OpenSkyDiver.app"
        b.logURL = scratchLog("missing")
        #expect(b.start(host: "127.0.0.1", port: freePort(), providerSpec: "fake:demo", keys: [:])
            == .failed(BrainLaunch.notInstalledMessage))
        #expect(!b.running)
    }

    @Test func brainThatExitsIsExplained() {
        let b = BrainProcess()
        b.install = BrainLaunch.Install(python: "/usr/bin/false")
        b.bundlePath = "/nonexistent/app/build/OpenSkyDiver.app"
        b.logURL = scratchLog("exits")
        b.startTimeout = 5
        guard case .failed(let why) = b.start(host: "127.0.0.1", port: freePort(), providerSpec: "fake:demo", keys: [:]) else {
            Issue.record("expected a failure")
            return
        }
        #expect(why.contains("brain.log") || why.hasPrefix("The brain stopped"))
        #expect(!b.running)
    }

    /// A stand-in brain that says what its stdin is, then waits for end of file.
    func standIn(_ name: String) throws -> (brain: BrainProcess, script: URL) {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("skydrift-brain-\(UUID().uuidString)")
        try """
        #!/bin/sh
        [ -p /dev/stdin ] && echo "stdin=pipe exit_with_parent=$SKYDRIFT_EXIT_WITH_PARENT"
        echo "SKYDRIFT_READY port=28765"
        exec cat
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let b = BrainProcess()
        b.install = BrainLaunch.Install(python: script.path)
        b.logURL = scratchLog(name)
        b.startTimeout = 5
        return (b, script)
    }

    func exits(_ p: Process, within seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        return !p.isRunning
    }

    /// The kernel closes our end of the pipe when the app dies, which is what
    /// closing it here stands for.
    @Test func brainReadsEndOfFileWhenTheAppGoesAway() throws {
        let (b, script) = try standIn("lifeline")
        defer { try? FileManager.default.removeItem(at: script) }
        #expect(b.start(host: "127.0.0.1", port: 0, providerSpec: "fake:demo", keys: [:]) == .started)
        let p = try #require(b.process), lifeline = try #require(b.lifeline)
        #expect(b.logHead().contains("stdin=pipe exit_with_parent=1"))
        // Another child of the app must not hold the pipe open.
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["30"]
        try other.run()
        defer { other.terminate() }
        #expect(!exits(p, within: 0.3))  // held open while the app lives
        try lifeline.fileHandleForWriting.close()
        #expect(exits(p, within: 2))
        #expect(p.terminationReason == .exit && p.terminationStatus == 0)  // end of file, no signal
        #expect(other.isRunning)
        b.stop()
        #expect(b.process == nil && b.lifeline == nil)
    }

    @Test func stoppingOrFailingLetsGoOfTheLifeline() throws {
        let (b, script) = try standIn("stop")
        defer { try? FileManager.default.removeItem(at: script) }
        #expect(b.start(host: "127.0.0.1", port: 0, providerSpec: "fake:demo", keys: [:]) == .started)
        b.stop()
        #expect(b.process == nil && b.lifeline == nil)
        b.install = BrainLaunch.Install(python: "/usr/bin/false")
        guard case .failed = b.start(host: "127.0.0.1", port: 0, providerSpec: "fake:demo", keys: [:]) else {
            Issue.record("expected a failure")
            return
        }
        #expect(b.process == nil && b.lifeline == nil)
    }

    @Test func hungBrainThatIgnoresTermIsKilledWithSigkill() throws {
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("skydrift-hung-\(UUID().uuidString)")
        try """
        #!/bin/sh
        trap '' TERM
        echo "SKYDRIFT_READY port=28765"
        while :; do /bin/sleep 0.1; done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        defer { try? FileManager.default.removeItem(at: script) }

        let b = BrainProcess()
        b.install = BrainLaunch.Install(python: script.path)
        b.logURL = scratchLog("hung")
        b.startTimeout = 5
        b.stopGrace = 0.25
        #expect(b.start(host: "127.0.0.1", port: 0, providerSpec: "fake:demo", keys: [:]) == .started)
        let p = try #require(b.process)
        let began = ContinuousClock.now
        b.stop()
        let elapsed = ContinuousClock.now - began
        #expect(!b.running && b.process == nil && b.lifeline == nil)
        #expect(!p.isRunning && p.terminationReason == .uncaughtSignal && p.terminationStatus == SIGKILL)
        #expect(elapsed < .seconds(2))
    }

    @Test(.enabled(if: BrainProcessTests.hasVenv)) func startsTheRepoBrainAndStopsIt() throws {
        let b = BrainProcess()
        b.install = BrainLaunch.Install(python: Self.venvPython, root: Self.root)
        b.logURL = scratchLog("live")
        let port = freePort()
        // A home of its own, with a path short enough for the control socket. In
        // the real one it would take the app's place for MCP.
        let home = "/tmp/osd-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let out = b.start(host: "127.0.0.1", port: port, providerSpec: "fake:demo", keys: ["OPENAI_API_KEY": "", "HOME": home])
        #expect(out == .started, "log: \(b.logTail())")
        #expect(b.running && b.spec == "fake:demo")
        #expect(BrainProcess.listening(host: "127.0.0.1", port: port))
        #expect(b.logTail().contains("provider=fake:demo"))
        b.stop()
        #expect(!b.running)
        Thread.sleep(forTimeInterval: 0.3)
        #expect(!BrainProcess.listening(host: "127.0.0.1", port: port))
    }
}
