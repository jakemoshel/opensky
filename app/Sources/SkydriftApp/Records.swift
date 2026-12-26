import Foundation
import os
import SkydriftClient
import SkydriftCore

/// One executed line and its six clocks (ms), for History.
struct Step: Identifiable, Codable, Equatable {
    enum Status: String, Codable { case done, active, waiting, todo, failed }
    var id: String  // cmd_id
    var line: String
    var text: String  // plain words: "Typed \"Jev\""
    var status: Status
    var ok = true
    var via = ""
    var see: Double?, send: Double?, think: Double?, act: Double?, app: Double?, check: Double?
    var waitedMs: Double?  // kept so older history files still load
    var clocks: [Double] { [see, send, think, act, app, check].map { $0 ?? 0 } }
    var totalMs: Double { clocks.reduce(0, +) }
}

struct TaskRecord: Identifiable, Codable, Equatable {
    var id: String  // "<session id>/<task id>"; plain task ids in older files
    var title: String
    var state: String  // active | queued | done | stopped
    var started: Date
    var ended: Date?
    var mode: String
    var notes: [String] = []
    var steps: [Step] = []
    var isOpen: Bool { state == "active" || state == "queued" }
    /// Seconds from start to end, or to now while it is open. nil when the app
    /// went away before the end was recorded.
    var duration: Double? { (ended ?? (isOpen ? Date() : nil))?.timeIntervalSince(started) }
}

/// The brain numbers tasks and commands from 1 again in every session, while
/// history keeps them all. So a session may only touch its own records.
extension [TaskRecord] {
    static func recordID(session: String, task: String) -> String { "\(session)/\(task)" }

    private func position(session: String, where match: (TaskRecord) -> Bool) -> Int? {
        let prefix = Self.recordID(session: session, task: "")
        return firstIndex { $0.id.hasPrefix(prefix) && match($0) }
    }

    /// Add or update the record of a task. The newest task comes first, capped at `limit`.
    func updating(_ t: TaskUpdated, session: String, mode: String, now: Date = Date(), limit: Int = HistoryStore.limit) -> [TaskRecord] {
        let id = Self.recordID(session: session, task: t.task_id)
        if let index = firstIndex(where: { $0.id == id }) {
            var record = self[index]
            record.state = t.state
            record.title = t.title
            if let notes = t.notes { record.notes = notes }
            if t.state == "done" || t.state == "stopped" { record.ended = record.ended ?? now }
            var out = self
            out[index] = record
            return out
        }
        var record = TaskRecord(id: id, title: t.title, state: t.state, started: now, mode: mode)
        if let notes = t.notes { record.notes = notes }
        if t.state == "done" || t.state == "stopped" { record.ended = now }
        guard limit > 0 else { return [] }
        var out: [TaskRecord] = []
        out.reserveCapacity(Swift.min(count + 1, limit))
        out.append(record)
        if limit > 1 { out.append(contentsOf: prefix(limit - 1)) }
        return out
    }

    /// Add a step to the session's active task, or replace the one with its id.
    func adding(_ step: Step, session: String) -> [TaskRecord] {
        guard let i = position(session: session, where: { $0.state == "active" }) else { return self }
        var out = self
        if let j = out[i].steps.firstIndex(where: { $0.id == step.id }) { out[i].steps[j] = step } else { out[i].steps.append(step) }
        return out
    }

    /// Put a command's timings on its step.
    func timing(_ c: ClockReport, session: String) -> [TaskRecord] {
        guard let i = position(session: session, where: { $0.steps.contains { $0.id == c.cmd_id } }),
              let j = self[i].steps.firstIndex(where: { $0.id == c.cmd_id }) else { return self }
        var out = self
        var step = out[i].steps[j]
        (step.see, step.send, step.think, step.act, step.app, step.check) = (c.obs, c.net, c.inf, c.disp, c.app, c.fb)
        out[i].steps[j] = step
        return out
    }

    /// Nothing more will be reported for the session's open tasks.
    func closing(session: String, now: Date = Date()) -> [TaskRecord] {
        let prefix = Self.recordID(session: session, task: "")
        return map { $0.id.hasPrefix(prefix) ? $0.stoppedIfOpen(at: now) : $0 }
    }
}

extension TaskRecord {
    func stoppedIfOpen(at end: Date?) -> TaskRecord {
        guard isOpen else { return self }
        var record = self
        record.state = "stopped"
        record.ended = ended ?? end
        return record
    }
}

extension Step {
    /// Plain words for a command that ran ("click 712 116" -> "Clicked").
    static func words(for line: String) -> String {
        guard let c = CommandParser.parse(line)?.command else { return line }
        switch c {
        case .type(let t): return "Typed \"\(t)\""
        case .click: return "Clicked"
        case .double: return "Double-clicked"
        case .press(let k): return "Pressed \(k.joined(separator: "+"))"
        case .scroll: return "Scrolled"
        case .drag: return "Dragged"
        case .move: return "Moved the pointer"
        case .wait(let ms): return "Waited \(ms) ms"
        case .say(let t): return "Said \"\(t)\""
        case .done(let t): return t.isEmpty ? "Done" : t
        case .inspect: return "Looked closer"
        case .openApp(let name): return "Opened \(name)"
        case .openURL(let url, _): return "Opened \(SafeURL.host(of: url) ?? url)"
        default: return line
        }
    }
}

/// History lives in one JSON file in Application Support.
/// Saves are coalesced and written asynchronously on a serial background queue
/// so `@MainActor` never blocks on JSON encoding or disk I/O.
final class HistoryStore: @unchecked Sendable {
    static let limit = 200
    static let defaultDebounce: TimeInterval = 0.3

    let url: URL
    private let debounce: TimeInterval
    private let queue = DispatchQueue(label: "ai.skydrift.history-store", qos: .utility)
    private let encoder = JSONEncoder()

    private struct Pending {
        var tasks: [TaskRecord]?
        var scheduled = false
    }
    private let pending = OSAllocatedUnfairLock(initialState: Pending())
    private var _diskWriteCount = 0

    /// Number of atomic disk writes completed (for tests and benchmarks).
    var diskWriteCount: Int { queue.sync { _diskWriteCount } }

    init(url: URL, debounce: TimeInterval = HistoryStore.defaultDebounce) {
        self.url = url
        self.debounce = debounce
    }

    static var standard: HistoryStore {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Skydrift")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return HistoryStore(url: dir.appendingPathComponent("history.json"))
    }

    /// Tasks still open in the file belong to a run that crashed. Their end is unknown.
    func load() -> [TaskRecord] {
        flush()
        guard let d = try? Data(contentsOf: url) else { return [] }
        return ((try? JSONDecoder().decode([TaskRecord].self, from: d)) ?? []).map { $0.stoppedIfOpen(at: nil) }
    }

    /// Schedule an asynchronous coalesced save of the latest snapshot.
    func save(_ tasks: [TaskRecord]) {
        let shouldSchedule = pending.withLock { state -> Bool in
            state.tasks = tasks
            if state.scheduled { return false }
            state.scheduled = true
            return true
        }
        guard shouldSchedule else { return }
        if debounce <= 0 {
            queue.async { self.writePending() }
        } else {
            queue.asyncAfter(deadline: .now() + debounce) { self.writePending() }
        }
    }

    /// Synchronously flush any pending save to disk so no history is lost on quit.
    func flush() {
        queue.sync {
            self.writePending()
        }
    }

    /// Clear history on disk immediately, superseding any pending save.
    func clear() {
        save([])
        flush()
    }

    private func writePending() {
        let snapshot: [TaskRecord]? = pending.withLock { state in
            state.scheduled = false
            let tasks = state.tasks
            state.tasks = nil
            return tasks
        }
        guard let snapshot else { return }
        writeToDisk(snapshot)
    }

    private func writeToDisk(_ tasks: [TaskRecord]) {
        do {
            let capped = tasks.count > Self.limit ? Array(tasks.prefix(Self.limit)) : tasks
            let data = try encoder.encode(capped)
            try data.write(to: url, options: .atomic)
            _diskWriteCount += 1
        } catch {
            NSLog("Skydrift: history not saved: %@", error.localizedDescription)
        }
    }
}
