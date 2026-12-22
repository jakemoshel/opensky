import Foundation
import Testing
@testable import SkydriftClient

@Suite struct LocalSpeechWorkerTests {
    /// Stands in for phonon_worker.py: its first run never answers, later runs do.
    private static let script = """
    import json, pathlib, sys, time
    marker = pathlib.Path(sys.argv[1]) / "started"
    hangs = not marker.exists()
    marker.touch()
    print("{}", flush=True)
    for line in sys.stdin:
        if hangs:
            time.sleep(60)
        print(json.dumps({"text": "hello"}), flush=True)
    """

    @Test func aTimedOutWorkerIsReplacedOnTheNextCall() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("speech-worker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("worker.py")
        try Self.script.write(to: script, atomically: true, encoding: .utf8)
        let manifest = folder.appendingPathComponent("phonon-nano.json")
        try JSONEncoder().encode(["python": "/usr/bin/python3", "worker": script.path, "model": folder.path]).write(to: manifest)

        let worker = try await LocalSpeechWorker.load(manifest)
        await #expect(throws: (any Error).self) { try await worker.transcribe([0, 0]) }
        #expect(try await worker.transcribe([0, 0]) == "hello")
        #expect(try await worker.transcribe([0, 0]) == "hello")
    }
}
