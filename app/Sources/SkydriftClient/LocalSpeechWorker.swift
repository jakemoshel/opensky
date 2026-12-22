import Darwin
import Foundation

/// A warm, local Python worker for Phonon transcription.
actor LocalSpeechWorker: SpeechTranscribing {
    struct Hypothesis: Decodable {
        let text: String
    }

    private struct Install: Decodable {
        let python: String
        let worker: String
        let model: String
    }

    private struct Request: Encodable {
        let utterance: Int
        let samples: Data
        let final: Bool
    }

    private enum WorkerError: Error {
        case invalidReply, stopped, timedOut
    }

    private let install: Install
    private var process: Process
    private var input: FileHandle
    private var output: FileHandle
    private var buffered = Data()
    private var failed = false  // a terminated process can still count as running for a moment

    static func load(_ manifest: URL) async throws -> LocalSpeechWorker {
        let worker = try LocalSpeechWorker(JSONDecoder().decode(Install.self, from: Data(contentsOf: manifest)))
        try await worker.checkReady()
        return worker
    }

    private init(_ install: Install) throws {
        self.install = install
        (process, input, output) = try Self.launch(install)
    }

    private static func launch(_ install: Install) throws -> (Process, FileHandle, FileHandle) {
        let p = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        p.executableURL = URL(fileURLWithPath: install.python)
        p.arguments = ["-I", "-u", install.worker, install.model]
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = FileHandle.nullDevice
        p.environment = ["PATH": "/usr/bin:/bin", "HF_HUB_OFFLINE": "1"]
        try p.run()
        return (p, stdin.fileHandleForWriting, stdout.fileHandleForReading)
    }

    /// A worker that timed out or crashed is replaced on the next call, so one bad call does not end voice input.
    private func restartIfNeeded() throws {
        guard failed || !process.isRunning else { return }
        failed = true  // stays set if the new worker does not get ready
        try? input.close()
        if process.isRunning { process.terminate() }
        buffered.removeAll()
        (process, input, output) = try Self.launch(install)
        try checkReady()
        failed = false
    }

    deinit {
        try? input.close()
        if process.isRunning { process.terminate() }
    }

    private func checkReady() throws {
        guard try readLine(timeout: .seconds(20)) == Data("{}".utf8) else { throw WorkerError.invalidReply }
    }

    func transcribe(_ audio: [Float]) throws -> String {
        try restartIfNeeded()
        let pcm = audio.withUnsafeBytes { Data($0) }
        var line = try JSONEncoder().encode(Request(utterance: 0, samples: pcm, final: true))
        line.append(0x0A)
        do {
            try input.write(contentsOf: line)
            return try JSONDecoder().decode(Hypothesis.self, from: readLine(timeout: .seconds(2))).text
        } catch {
            failed = true
            if process.isRunning { process.terminate() }
            throw error
        }
    }

    private func readLine(timeout: Duration) throws -> Data {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while buffered.count < 65536 {
            if let newline = buffered.firstIndex(of: 0x0A) {
                let line = Data(buffered[..<newline])
                buffered.removeSubrange(...newline)
                return line
            }
            let remaining = (deadline - clock.now).components
            let ms = remaining.seconds * 1000 + remaining.attoseconds / 1_000_000_000_000_000
            guard ms > 0 else { throw WorkerError.timedOut }
            var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(ms))
            if ready == 0 { throw WorkerError.timedOut }
            if ready < 0 {
                if errno == EINTR { continue }
                throw WorkerError.stopped
            }
            let next = output.availableData
            guard !next.isEmpty else { throw WorkerError.stopped }
            buffered.append(next)
        }
        throw WorkerError.invalidReply
    }
}
