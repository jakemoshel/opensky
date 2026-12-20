import Foundation

/// Read the model-call metadata embedded in the private session logs.
/// The broader diagnostic records can include transcripts and never enter this model.
public enum ModelCallLog {
    public enum Location: String, Decodable, Sendable {
        case local, cloud

        public var title: String { self == .local ? "Local" : "Cloud" }
    }

    public struct Entry: Identifiable, Equatable, Sendable {
        public let id: String
        public let requestNumber: Int?
        public var groupID: String {
            guard let requestNumber else { return "ungrouped" }
            return String(id.prefix { $0 != "/" }) + "/task-\(requestNumber)"
        }
        public let date: Date?
        public let location: Location
        public let model: String
        public var modelTitle: String { model == "opendive-23m" ? "Local Gate Model" : model }
        public let operation: String
        public let outcome: String?
        public let milliseconds: Double?
        public let firstTokenMilliseconds: Double?
        public let inputTokens: Int?
        public let outputTokens: Int?
        public let cachedInputTokens: Int?
        public let images: Int?
    }

    private struct SessionHeader: Decodable {
        var type: String
        var at: Double?
    }

    private struct Record: Decodable {
        var type: String
        var t: Double
        var call_id: String?
        var request_number: Int?
        var location: Location
        var model: String
        var operation: String
        var outcome: String?
        var ms: Double?
        var ttft_ms: Double?
        var input_tokens: Int?
        var output_tokens: Int?
        var cached_input_tokens: Int?
        var images: Int?
    }

    public static func recent(in directory: URL = AppLog.folder) throws -> [Entry] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
        let files = urls.compactMap { url -> (url: URL, modified: Date)? in
            guard url.pathExtension == "jsonl", url.lastPathComponent.hasPrefix("s_"),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, let modified = values.contentModificationDate else { return nil }
            return (url, modified)
        }
        .sorted { $0.modified > $1.modified }

        return try files.prefix(8).flatMap { file in
            try read(file.url).map { (entry: $0, modified: file.modified) }
        }
        .sorted {
            ($0.entry.date ?? $0.modified) > ($1.entry.date ?? $1.modified)
        }
        .prefix(100).map(\.entry)
    }

    private static func read(_ url: URL) throws -> [Entry] {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // The brain may rotate the file after the directory listing.
            return []
        }
        defer { try? handle.close() }

        let decoder = JSONDecoder()
        let header = try handle.read(upToCount: 4_096)?.split(separator: 10, maxSplits: 1).first
        let start = header.flatMap { try? decoder.decode(SessionHeader.self, from: Data($0)) }
        let epoch = start?.type == "session" ? start?.at : nil
        let end = try handle.seekToEnd()
        let offset = end > 512 * 1024 ? end - 512 * 1024 : 0
        try handle.seek(toOffset: offset)
        let tail = try handle.read(upToCount: Int(end - offset)) ?? Data()
        let marker = Data("\"model_call".utf8)
        let action = Data("\"local_action\"".utf8)
        let lines = tail.split(separator: 10, omittingEmptySubsequences: false)
        var seen = Set<String>()
        let session = url.deletingPathExtension().lastPathComponent

        // Walk backwards so a completion supersedes its matching start.
        return lines.dropFirst(offset == 0 ? 0 : 1).reversed().compactMap { line in
            guard line.range(of: marker) != nil || line.range(of: action) != nil,
                  let row = try? decoder.decode(Record.self, from: Data(line)),
                  row.type == "model_call" || row.type == "model_call_started" || row.type == "local_action" else { return nil }
            let id = session + "/" + (row.call_id ?? "\(row.t)/\(row.operation)")
            guard seen.insert(id).inserted else { return nil }
            return Entry(id: id, requestNumber: row.request_number, date: epoch.map { Date(timeIntervalSince1970: $0 + row.t) },
                         location: row.location, model: row.model, operation: row.operation, outcome: row.outcome,
                         milliseconds: row.ms, firstTokenMilliseconds: row.ttft_ms, inputTokens: row.input_tokens,
                         outputTokens: row.output_tokens, cachedInputTokens: row.cached_input_tokens, images: row.images)
        }
    }
}
