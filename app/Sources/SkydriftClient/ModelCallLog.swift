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

    private static let tailWindow = 512 * 1024
    private static let maxFiles = 8
    private static let maxCachedFiles = 32
    private static let maxEntriesPerFile = 2_000
    private static let modelCallMarker = Data("\"model_call".utf8)
    private static let localActionMarker = Data("\"local_action\"".utf8)

    private struct FileMeta {
        let url: URL
        let modified: Date
        let size: UInt64
        let fileID: AnyHashable?
    }

    private struct CachedFile {
        var modified: Date
        var size: UInt64
        var fileID: AnyHashable?
        var epoch: Double?
        var parsedOffset: UInt64
        var entries: [Entry]
        var lastAccess: UInt64
    }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var files: [String: CachedFile] = [:]
        private var accessCounter: UInt64 = 0
        private var decoders: [JSONDecoder] = []

        func lookup(_ key: String) -> CachedFile? {
            lock.lock()
            defer { lock.unlock() }
            guard var cached = files[key] else { return nil }
            accessCounter &+= 1
            cached.lastAccess = accessCounter
            files[key] = cached
            return cached
        }

        func store(_ key: String, _ value: CachedFile) {
            lock.lock()
            defer { lock.unlock() }
            accessCounter &+= 1
            var entry = value
            entry.lastAccess = accessCounter
            files[key] = entry
            if files.count > ModelCallLog.maxCachedFiles {
                if let oldestKey = files.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key {
                    files.removeValue(forKey: oldestKey)
                }
            }
        }

        func remove(_ key: String) {
            lock.lock()
            defer { lock.unlock() }
            files.removeValue(forKey: key)
        }

        func clear() {
            lock.lock()
            defer { lock.unlock() }
            files.removeAll()
            accessCounter = 0
        }

        func withDecoder<T>(_ body: (JSONDecoder) throws -> T) rethrows -> T {
            let decoder: JSONDecoder = {
                lock.lock()
                defer { lock.unlock() }
                return decoders.popLast() ?? JSONDecoder()
            }()
            defer {
                lock.lock()
                if decoders.count < 8 {
                    decoders.append(decoder)
                }
                lock.unlock()
            }
            return try body(decoder)
        }
    }

    private static let cache = Cache()

    static func clearCache() {
        cache.clear()
    }

    public static func recent(in directory: URL = AppLog.folder, limit: Int = 100) throws -> [Entry] {
        guard limit > 0 else { return [] }
        let keys: Set<URLResourceKey> = [
            .contentModificationDateKey,
            .fileSizeKey,
            .fileResourceIdentifierKey,
            .isRegularFileKey,
        ]
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }

        var topFiles: [FileMeta] = []
        topFiles.reserveCapacity(maxFiles + 1)
        for url in urls {
            guard url.pathExtension == "jsonl", url.lastPathComponent.hasPrefix("s_"),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate else { continue }
            if topFiles.count == maxFiles, let oldest = topFiles.last, modified < oldest.modified {
                continue
            }
            let meta = FileMeta(
                url: url,
                modified: modified,
                size: UInt64(max(0, values.fileSize ?? 0)),
                fileID: values.fileResourceIdentifier as? AnyHashable
            )
            var idx = topFiles.count
            while idx > 0 && meta.modified > topFiles[idx - 1].modified {
                idx -= 1
            }
            topFiles.insert(meta, at: idx)
            if topFiles.count > maxFiles {
                topFiles.removeLast()
            }
        }

        var collected: [(entry: Entry, sortTime: Double)] = []
        collected.reserveCapacity(limit)

        for (index, file) in topFiles.enumerated() {
            if index > 0 && collected.count >= limit {
                collected.sort { $0.sortTime > $1.sortTime }
                if collected.count > limit {
                    collected.removeLast(collected.count - limit)
                }
                if collected[limit - 1].sortTime >= file.modified.timeIntervalSince1970 {
                    break
                }
            }
            let entries = try readCached(file)
            let fallbackTime = file.modified.timeIntervalSince1970
            for entry in entries {
                collected.append((entry, entry.date?.timeIntervalSince1970 ?? fallbackTime))
            }
        }

        collected.sort { $0.sortTime > $1.sortTime }
        if collected.count > limit {
            return collected.prefix(limit).map(\.entry)
        }
        return collected.map(\.entry)
    }

    private static func readCached(_ file: FileMeta) throws -> [Entry] {
        let key = file.url.standardizedFileURL.path
        let cached = cache.lookup(key)

        if let cached,
           cached.size == file.size,
           cached.modified == file.modified,
           cached.fileID == file.fileID {
            return cached.entries
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: file.url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // The brain may rotate the file after the directory listing.
            cache.remove(key)
            return []
        }
        defer { try? handle.close() }

        let end = try handle.seekToEnd()
        let session = file.url.deletingPathExtension().lastPathComponent

        // Incremental read when the same file grew and the delta fits within the tail window.
        if let cached,
           cached.fileID == file.fileID,
           cached.parsedOffset > 0,
           end >= cached.parsedOffset,
           end > cached.size,
           end - cached.parsedOffset <= UInt64(tailWindow) {
            try handle.seek(toOffset: cached.parsedOffset)
            let delta = try handle.read(upToCount: Int(end - cached.parsedOffset)) ?? Data()
            let newParsedOffset: UInt64
            if let lastNL = delta.lastIndex(of: 10) {
                newParsedOffset = cached.parsedOffset + UInt64(lastNL - delta.startIndex + 1)
            } else {
                newParsedOffset = cached.parsedOffset
            }
            let newEntries = cache.withDecoder { decoder in
                parseLines(delta, dropFirst: false, session: session, epoch: cached.epoch, decoder: decoder)
            }
            let merged: [Entry]
            if newEntries.isEmpty {
                merged = cached.entries
            } else {
                var seen = Set<String>()
                var combined: [Entry] = []
                combined.reserveCapacity(min(newEntries.count + cached.entries.count, maxEntriesPerFile))
                for entry in newEntries where seen.insert(entry.id).inserted {
                    combined.append(entry)
                    if combined.count == maxEntriesPerFile { break }
                }
                if combined.count < maxEntriesPerFile {
                    for entry in cached.entries where seen.insert(entry.id).inserted {
                        combined.append(entry)
                        if combined.count == maxEntriesPerFile { break }
                    }
                }
                merged = combined
            }
            cache.store(key, CachedFile(
                modified: file.modified,
                size: end,
                fileID: file.fileID,
                epoch: cached.epoch,
                parsedOffset: newParsedOffset,
                entries: merged,
                lastAccess: 0
            ))
            return merged
        }

        // Full tail-window read (cold cache, truncation/rotation, in-place overwrite, or large jump).
        let offset: UInt64 = end > UInt64(tailWindow) ? end - UInt64(tailWindow) : 0
        let headerBytes: Data?
        if offset > 0 {
            try handle.seek(toOffset: 0)
            headerBytes = try handle.read(upToCount: 4_096)?.split(separator: 10, maxSplits: 1).first
        } else {
            headerBytes = nil
        }

        try handle.seek(toOffset: offset)
        let tail = try handle.read(upToCount: Int(end - offset)) ?? Data()
        let parsedOffset: UInt64
        if let lastNL = tail.lastIndex(of: 10) {
            parsedOffset = offset + UInt64(lastNL - tail.startIndex + 1)
        } else {
            parsedOffset = offset
        }

        let (epoch, entries): (Double?, [Entry]) = cache.withDecoder { decoder in
            let firstLine = headerBytes ?? tail.split(separator: 10, maxSplits: 1).first
            let start = firstLine.flatMap { try? decoder.decode(SessionHeader.self, from: Data($0)) }
            let epoch = start?.type == "session" ? start?.at : nil
            let parsed = parseLines(tail, dropFirst: offset > 0, session: session, epoch: epoch, decoder: decoder)
            return (epoch, parsed)
        }

        cache.store(key, CachedFile(
            modified: file.modified,
            size: end,
            fileID: file.fileID,
            epoch: epoch,
            parsedOffset: parsedOffset,
            entries: entries,
            lastAccess: 0
        ))
        return entries
    }

    private static func parseLines(
        _ data: Data,
        dropFirst: Bool,
        session: String,
        epoch: Double?,
        decoder: JSONDecoder
    ) -> [Entry] {
        guard !data.isEmpty else { return [] }
        let lines = data.split(separator: 10, omittingEmptySubsequences: false)
        var seen = Set<String>()
        var result: [Entry] = []

        // Walk backwards so a completion supersedes its matching start.
        for line in lines.dropFirst(dropFirst ? 1 : 0).reversed() {
            guard !line.isEmpty,
                  line.range(of: modelCallMarker) != nil || line.range(of: localActionMarker) != nil,
                  let row = try? decoder.decode(Record.self, from: Data(line)),
                  row.type == "model_call" || row.type == "model_call_started" || row.type == "local_action" else {
                continue
            }
            let id = session + "/" + (row.call_id ?? "\(row.t)/\(row.operation)")
            guard seen.insert(id).inserted else { continue }
            result.append(Entry(
                id: id,
                requestNumber: row.request_number,
                date: epoch.map { Date(timeIntervalSince1970: $0 + row.t) },
                location: row.location,
                model: row.model,
                operation: row.operation,
                outcome: row.outcome,
                milliseconds: row.ms,
                firstTokenMilliseconds: row.ttft_ms,
                inputTokens: row.input_tokens,
                outputTokens: row.output_tokens,
                cachedInputTokens: row.cached_input_tokens,
                images: row.images
            ))
            if result.count == maxEntriesPerFile { break }
        }
        return result
    }
}
