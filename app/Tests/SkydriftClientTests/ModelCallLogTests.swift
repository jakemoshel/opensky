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
        #expect(rows.map(\.location) == [.local, .cloud])
        #expect(rows[0].groupID == "ungrouped")
        #expect(rows[1].groupID == "s_a/task-7")
        #expect(rows[0].outcome == nil)
        #expect(rows[1].outcome == "ok")
        #expect(rows[1].cachedInputTokens == 64)
        #expect(rows[1].date == Date(timeIntervalSince1970: 1_700_000_002))
    }

    @Test func readsKnownFallbackReasonsWithoutDisplayingRawText() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = """
        {"type":"session","at":1700000000.0}
        {"type":"model_call_started","t":1,"call_id":"a","location":"local","model":"Vision decider","operation":"screen_target"}
        {"type":"model_call","t":2,"call_id":"a","location":"local","model":"Vision decider","operation":"screen_target","outcome":"fallback","reason":"low_confidence","images":1}
        {"type":"model_call","t":3,"call_id":"b","location":"local","model":"Vision decider","operation":"screen_target","outcome":"fallback","reason":"raw provider error"}
        """
        try data.write(to: directory.appendingPathComponent("s_a.jsonl"), atomically: true, encoding: .utf8)
        let rows = try ModelCallLog.recent(in: directory)
        #expect(rows.count == 2)
        #expect(rows.map(\.outcome) == ["fallback", "fallback"])
        #expect(rows.map(\.fallbackReason) == [nil, .lowConfidence])
        #expect(rows.last?.fallbackReason?.title == "Low confidence")
    }

    @Test func oldEndpointLabelsAreHiddenWithoutChangingSlashModelIdentifiers() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = """
        {"type":"session","at":1700000000.0}
        {"type":"model_call_started","t":1,"call_id":"a","location":"local","model":"systemone:http://localhost:8000/private-route","operation":"decision"}
        {"type":"model_call","t":2,"call_id":"a","location":"local","model":"systemone:http://localhost:8000/private-route","operation":"decision","outcome":"ok"}
        {"type":"model_call","t":3,"call_id":"b","location":"cloud","model":"openai-compatible:https://user:private-password@example.invalid/private-route","operation":"plan","outcome":"ok"}
        {"type":"model_call","t":4,"call_id":"c","location":"cloud","model":"openrouter:google/gemini-3.1","operation":"plan","outcome":"ok"}
        {"type":"model_call_started","t":5,"call_id":"d","location":"cloud","model":"opendecider:https://example.invalid/private-route","operation":"decision"}
        """
        try data.write(to: directory.appendingPathComponent("s_a.jsonl"), atomically: true, encoding: .utf8)

        let rows = try ModelCallLog.recent(in: directory)

        #expect(rows.map(\.model) == ["System One", "openrouter:google/gemini-3.1", "Model endpoint", "System One"])
        #expect(rows.map(\.location) == [.cloud, .cloud, .cloud, .local])
    }

    @Test func missingDirectoryIsAnEmptyLog() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(try ModelCallLog.recent(in: url).isEmpty)
    }
}
