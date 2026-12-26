import Foundation
import Testing
@testable import SkydriftClient

struct ModelCallLogTests {
    @Test func readsOnlyModelCallMetadataAndPairsCompletionWithStart() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = """
        {"type":"session","at":1700000000.0}
        {"type":"heard","text":"private transcript"}
        {"type":"model_call_started","t":1,"call_id":"a","location":"cloud","model":"kimi","operation":"plan"}
        {"type":"model_call","t":2,"request_number":7,"call_id":"a","location":"cloud","model":"kimi","operation":"plan","ms":800,"outcome":"ok","images":1,"cached_input_tokens":64,"text":"ignore me"}
        {"type":"model_call_started","t":3,"call_id":"b","location":"local","model":"opendive-23m","operation":"speech_timing"}
        {"type":"model_call",
        """
        try data.write(to: directory.appendingPathComponent("s_a.jsonl"), atomically: true, encoding: .utf8)
        try data.write(to: directory.appendingPathComponent("app.log.jsonl"), atomically: true, encoding: .utf8)

        let rows = try ModelCallLog.recent(in: directory)

        #expect(rows.map(\.model) == ["opendive-23m", "kimi"])
        #expect(rows.map(\.modelTitle) == ["Local Gate Model", "kimi"])
        #expect(rows.map(\.location) == [.local, .cloud])
        #expect(rows[0].groupID == "ungrouped")
        #expect(rows[1].groupID == "s_a/task-7")
        #expect(rows[0].outcome == nil)
        #expect(rows[1].outcome == "ok")
        #expect(rows[1].cachedInputTokens == 64)
        #expect(rows[1].date == Date(timeIntervalSince1970: 1_700_000_002))
    }

    @Test func missingDirectoryIsAnEmptyLog() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(try ModelCallLog.recent(in: url).isEmpty)
    }

    @Test func incrementalAppendReadsNewEntriesAndSupersedesStartedCall() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("s_live.jsonl")
        let initial = """
        {"type":"session","at":1700000000.0}
        {"type":"model_call_started","t":1,"request_number":1,"call_id":"c1","location":"cloud","model":"kimi","operation":"plan"}

        """
        try initial.write(to: file, atomically: true, encoding: .utf8)

        let first = try ModelCallLog.recent(in: directory)
        #expect(first.count == 1)
        #expect(first[0].id == "s_live/c1")
        #expect(first[0].outcome == nil)

        // Idle re-read hits cache and returns identical results.
        let cached = try ModelCallLog.recent(in: directory)
        #expect(cached == first)

        // Append completion for c1 and a new local_action c2 in place (same inode).
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        let delta = """
        {"type":"model_call","t":2,"request_number":1,"call_id":"c1","location":"cloud","model":"kimi","operation":"plan","outcome":"ok","ms":250}
        {"type":"local_action","t":3,"request_number":1,"call_id":"c2","location":"local","model":"opendive-23m","operation":"speech_timing","outcome":"ok","ms":12}

        """
        try handle.write(contentsOf: Data(delta.utf8))
        try handle.close()

        let updated = try ModelCallLog.recent(in: directory)
        #expect(updated.map(\.id) == ["s_live/c2", "s_live/c1"])
        #expect(updated[1].outcome == "ok")
        #expect(updated[1].milliseconds == 250)
    }

    @Test func incrementalAppendHandlesPartialTrailingLine() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("s_partial.jsonl")
        let initial = "{\"type\":\"session\",\"at\":1700000000.0}\n"
            + "{\"type\":\"model_call\",\"t\":1,\"call_id\":\"c1\",\"location\":\"local\",\"model\":\"opendive-23m\",\"operation\":\"gate\",\"outcome\":\"ok\",\"ms\":8}\n"
            + "{\"type\":\"model_call\",\"t\":2,\"call_id\":\"c2\""
        try initial.write(to: file, atomically: true, encoding: .utf8)

        let first = try ModelCallLog.recent(in: directory)
        #expect(first.map(\.id) == ["s_partial/c1"])

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        let rest = ",\"location\":\"cloud\",\"model\":\"kimi\",\"operation\":\"plan\",\"outcome\":\"ok\",\"ms\":99}\n"
        try handle.write(contentsOf: Data(rest.utf8))
        try handle.close()

        let second = try ModelCallLog.recent(in: directory)
        #expect(second.map(\.id) == ["s_partial/c2", "s_partial/c1"])
        #expect(second[0].milliseconds == 99)
    }

    @Test func truncationAndCorruptedLinesTriggerCleanReread() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("s_rot.jsonl")
        var big = "{\"type\":\"session\",\"at\":1700000000.0}\n"
        for i in 1...40 {
            big += "{\"type\":\"model_call\",\"t\":\(i),\"call_id\":\"old_\(i)\",\"location\":\"cloud\",\"model\":\"kimi\",\"operation\":\"plan\",\"outcome\":\"ok\",\"ms\":100}\n"
        }
        try big.write(to: file, atomically: true, encoding: .utf8)
        #expect(try ModelCallLog.recent(in: directory).count == 40)

        // Truncate in-place with corrupted lines + one valid line.
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.seek(toOffset: 0)
        let rotated = """
        {"type":"session","at":1700050000.0}
        not valid json at all
        {"type":"model_call","t":1,BROKEN
        {"type":"model_call","t":2,"call_id":"after_truncate","location":"local","model":"opendive-23m","operation":"gate","outcome":"ok","ms":5}
        {"type":"model_call","t":3,"call_id":"partial
        """
        try handle.write(contentsOf: Data(rotated.utf8))
        try handle.close()

        let after = try ModelCallLog.recent(in: directory)
        #expect(after.map(\.id) == ["s_rot/after_truncate"])
        #expect(after[0].date == Date(timeIntervalSince1970: 1_700_050_002))
    }

    @Test func atomicReplacementWithLargerFileTriggersFullReread() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = directory.appendingPathComponent("s_replace.jsonl")
        let small = """
        {"type":"session","at":1700000000.0}
        {"type":"model_call","t":1,"call_id":"old_call","location":"cloud","model":"kimi","operation":"plan","outcome":"ok","ms":50}

        """
        try small.write(to: file, atomically: true, encoding: .utf8)
        #expect(try ModelCallLog.recent(in: directory).map(\.id) == ["s_replace/old_call"])

        // Atomically replace with a larger file (new inode).
        var larger = "{\"type\":\"session\",\"at\":1700001000.0}\n"
        for i in 1...5 {
            larger += "{\"type\":\"model_call\",\"t\":\(i),\"call_id\":\"new_\(i)\",\"location\":\"cloud\",\"model\":\"kimi\",\"operation\":\"plan\",\"outcome\":\"ok\",\"ms\":60}\n"
        }
        try larger.write(to: file, atomically: true, encoding: .utf8)

        let rows = try ModelCallLog.recent(in: directory)
        #expect(rows.map(\.id) == ["s_replace/new_5", "s_replace/new_4", "s_replace/new_3", "s_replace/new_2", "s_replace/new_1"])
    }

    @Test func earlyStopRespectsLimitAndOverlappingTimestamps() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // Older file has an entry at t = base + 500; newer file has entries at base + 100..base + 115.
        let olderFile = directory.appendingPathComponent("s_older.jsonl")
        let olderContent = """
        {"type":"session","at":1700000000.0}
        {"type":"model_call","t":500,"call_id":"overlap","location":"cloud","model":"kimi","operation":"plan","outcome":"ok","ms":10}

        """
        try olderContent.write(to: olderFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(600)], ofItemAtPath: olderFile.path)

        let newerFile = directory.appendingPathComponent("s_newer.jsonl")
        var newerContent = "{\"type\":\"session\",\"at\":1700000000.0}\n"
        for i in 1...15 {
            newerContent += "{\"type\":\"model_call\",\"t\":\(100 + i),\"call_id\":\"n_\(i)\",\"location\":\"local\",\"model\":\"opendive-23m\",\"operation\":\"gate\",\"outcome\":\"ok\",\"ms\":4}\n"
        }
        try newerContent.write(to: newerFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(700)], ofItemAtPath: newerFile.path)

        let rows = try ModelCallLog.recent(in: directory, limit: 5)
        #expect(rows.count == 5)
        #expect(rows.first?.id == "s_older/overlap")
        #expect(rows.dropFirst().map(\.id) == ["s_newer/n_15", "s_newer/n_14", "s_newer/n_13", "s_newer/n_12"])
    }

    @Test func boundedCacheHandlesLargeDirectoryCleanly() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<60 {
            let file = directory.appendingPathComponent(String(format: "s_%03d.jsonl", i))
            let content = """
            {"type":"session","at":\(1_700_000_000 + i * 10)}
            {"type":"model_call","t":1,"call_id":"c_\(i)","location":"local","model":"opendive-23m","operation":"gate","outcome":"ok","ms":3}

            """
            try content.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(Double(i * 10 + 5))], ofItemAtPath: file.path)
        }

        let rows = try ModelCallLog.recent(in: directory)
        #expect(rows.count == 8)
        #expect(rows.first?.id == "s_059/c_59")
        #expect(rows.last?.id == "s_052/c_52")
    }
}
