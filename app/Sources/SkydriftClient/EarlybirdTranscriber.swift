import Darwin
import Foundation

/// A warm, local Python worker. Only new PCM samples cross the pipe.
actor LocalSpeechWorker: SpeechTranscribing {
    struct Hypothesis: Decodable {
        let text: String
        let confidence: Double?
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

    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private var buffered = Data()
    private var utterance: Int?
    private var samplesSent = 0

    static func configured(in folder: URL) async -> LocalSpeechWorker? {
        let manifest = folder.appendingPathComponent("earlybird.json")
        guard let data = try? Data(contentsOf: manifest) else { return nil }
        do {
            return try await load(data)
        } catch {
            NSLog("Skydrift: Earlybird unavailable, using Parakeet: %@", error.localizedDescription)
            return nil
        }
    }

    static func load(_ manifest: URL) async throws -> LocalSpeechWorker {
        try await load(Data(contentsOf: manifest))
    }

    private static func load(_ data: Data) async throws -> LocalSpeechWorker {
        let worker = try LocalSpeechWorker(JSONDecoder().decode(Install.self, from: data))
        try await worker.checkReady()
        return worker
    }

    func transcribe(_ samples: [Float]) throws -> String {
        utterance = nil
        return try update(samples, utterance: 0, final: true).text
    }

    private init(_ install: Install) throws {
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
        process = p
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
    }

    deinit {
        try? input.close()
        if process.isRunning { process.terminate() }
    }

    private func checkReady() throws {
        guard try readLine(timeout: .seconds(20)) == Data("{}".utf8) else { throw WorkerError.invalidReply }
    }

    func update(_ audio: [Float], utterance id: Int, final: Bool) throws -> Hypothesis {
        guard process.isRunning else { throw WorkerError.stopped }
        if utterance != id {
            utterance = id
            samplesSent = 0
        }
        let offset = samplesSent
        let pcm = audio.withUnsafeBytes { Data($0.dropFirst(offset * MemoryLayout<Float>.size)) }
        var line = try JSONEncoder().encode(Request(utterance: id, samples: pcm, final: final))
        line.append(0x0A)
        do {
            try input.write(contentsOf: line)
            let reply = try JSONDecoder().decode(Hypothesis.self, from: readLine(timeout: .seconds(2)))
            samplesSent = audio.count
            return reply
        } catch {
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
