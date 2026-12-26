import Foundation
import Testing
@testable import SkydriftApp
@testable import SkydriftCore

/// The brain numbers tasks and commands from 1 again in every session, and
/// history keeps the records of all of them.
@Suite struct HistoryRecordsTests {
    let command = "c_000000000013"
    let monday = Date(timeIntervalSince1970: 1_000_000)
    let tuesday = Date(timeIntervalSince1970: 1_086_400)

    func task(_ state: String, _ title: String) -> TaskUpdated { TaskUpdated(taskID: "4", state: state, title: title) }
    func step(_ line: String) -> Step { Step(id: command, line: line, text: line, status: .done) }
    func timings(_ think: Double) -> ClockReport { ClockReport(cmd_id: command, inf: think) }

    func store(_ json: String? = nil) throws -> HistoryStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("skydrift-history-\(UUID().uuidString).json")
        if let json { try Data(json.utf8).write(to: url) }
        return HistoryStore(url: url)
    }

    @Test func taskFourOfANewSessionIsANewRecord() {
        let first = [TaskRecord]()
            .updating(task("active", "Open Discord"), session: "s_a", mode: "drive", now: monday)
            .adding(step("click 147 327"), session: "s_a")
            .timing(timings(100), session: "s_a")
            .updating(task("done", "Open Discord"), session: "s_a", mode: "drive", now: monday + 5)
        let both = first
            .updating(task("active", "Scroll down a little more"), session: "s_b", mode: "background", now: tuesday)
            .timing(timings(999), session: "s_b")  // its step is not there yet: must not land on Monday's
            .adding(step("scroll down 360"), session: "s_b")
            .timing(timings(200), session: "s_b")
        #expect(both.map(\.id) == ["s_b/4", "s_a/4"])
        #expect(both[1] == first[0])
        #expect(both[0].title == "Scroll down a little more" && both[0].started == tuesday && both[0].mode == "background")
        #expect(both[0].steps.map(\.line) == ["scroll down 360"])
        #expect(both[0].steps[0].think == 200 && both[1].steps[0].think == 100)
    }

    @Test func aTaskIsUpdatedInPlaceWithinItsSession() {
        let t = [TaskRecord]()
            .updating(task("queued", "Open"), session: "s_a", mode: "drive", now: monday)
            .updating(task("active", "Open Dia"), session: "s_a", mode: "drive", now: monday + 1)
            .adding(step("wait 1"), session: "s_a")
            .adding(step("wait 2"), session: "s_a")
            .updating(task("done", "Open Dia"), session: "s_a", mode: "drive", now: monday + 3)
            .updating(task("done", "Open Dia"), session: "s_a", mode: "drive", now: monday + 9)
        #expect(t.count == 1 && t[0].title == "Open Dia" && t[0].steps.map(\.line) == ["wait 2"])
        #expect(t[0].duration == 3)
    }

    @Test func closingASessionStopsOnlyItsOpenTasks() {
        let open = [TaskRecord]()
            .updating(task("active", "A"), session: "s_a", mode: "drive", now: monday)
            .updating(task("queued", "B"), session: "s_b", mode: "drive", now: monday)
            .updating(TaskUpdated(taskID: "5", state: "done", title: "C"), session: "s_b", mode: "drive", now: monday + 1)
        let closed = open.closing(session: "s_b", now: monday + 7)
        #expect(closed.map(\.state) == ["done", "stopped", "active"])
        #expect(closed.map(\.duration).prefix(2) == [0, 7])
        // A session id that starts with another one is another session.
        #expect(open.closing(session: "s_") == open)
    }

    @Test func tasksLeftOpenByACrashLoadAsStopped() throws {
        let s = try store()
        defer { try? FileManager.default.removeItem(at: s.url) }
        s.save([TaskRecord]().updating(task("active", "A"), session: "s_a", mode: "drive", now: monday)
            .updating(TaskUpdated(taskID: "5", state: "queued", title: "B"), session: "s_a", mode: "drive", now: monday))
        let loaded = s.load()
        #expect(loaded.map(\.state) == ["stopped", "stopped"])
        #expect(loaded.allSatisfy { $0.ended == nil && $0.duration == nil })
        #expect(loaded.adding(step("wait 1"), session: "s_a") == loaded)
        #expect(loaded.adding(step("wait 1"), session: "s_b") == loaded)
    }

    @Test func filesWithPlainTaskIdsStillLoad() throws {
        let s = try store("""
        [{"id":"4","title":"Old","state":"active","started":0,"mode":"drive","notes":[],
          "steps":[{"id":"\(command)","line":"wait 1","text":"Waited","status":"done","ok":true,"via":"","think":5,"waitedMs":3}]},
         {"id":"3","title":"Older","state":"done","started":0,"ended":2,"mode":"drive","notes":[],"steps":[]}]
        """)
        defer { try? FileManager.default.removeItem(at: s.url) }
        let old = s.load()
        #expect(old.map(\.id) == ["4", "3"] && old.map(\.state) == ["stopped", "done"] && old[1].duration == 2)
        let new = old.updating(task("active", "New"), session: "s_b", mode: "drive", now: monday).timing(timings(9), session: "s_b")
        #expect(new.map(\.id) == ["s_b/4", "4", "3"])
        #expect(Array(new.dropFirst()) == old)
    }

    @Test func updatingCapsInMemoryTasksAtHistoryLimit() {
        var records: [TaskRecord] = []
        for i in 0..<5_000 {
            records = records.updating(
                TaskUpdated(taskID: "\(i)", state: "done", title: "Task \(i)"),
                session: "s_bulk",
                mode: "drive",
                now: monday.addingTimeInterval(Double(i))
            )
        }
        #expect(records.count == HistoryStore.limit)
        #expect(records.first?.id == "s_bulk/4999")
        #expect(records.last?.id == "s_bulk/\(5_000 - HistoryStore.limit)")

        // Updating an existing task in a full list updates in place without evicting.
        let updated = records.updating(
            TaskUpdated(taskID: "4999", state: "done", title: "Task 4999 edited"),
            session: "s_bulk",
            mode: "drive",
            now: tuesday
        )
        #expect(updated.count == HistoryStore.limit)
        #expect(updated.first?.title == "Task 4999 edited")
        #expect(updated.last?.id == records.last?.id)
    }

    @Test func rapidBurstCoalescesWritesAndFlushPersistsLatestState() throws {
        let s = try store()
        defer { try? FileManager.default.removeItem(at: s.url) }

        var tasks: [TaskRecord] = []
        for t in 0..<50 {
            let tid = "\(t + 1)"
            tasks = tasks.updating(TaskUpdated(taskID: tid, state: "active", title: "Burst \(t)"), session: "s_burst", mode: "drive", now: monday)
            s.save(tasks)
            for stepIndex in 0..<15 {
                let cid = "c_\(t)_\(stepIndex)"
                tasks = tasks.adding(Step(id: cid, line: "click \(stepIndex) 0", text: "Clicked", status: .done, ok: true, via: "ax"), session: "s_burst")
                tasks = tasks.timing(ClockReport(cmd_id: cid, obs: 5, net: 3, inf: 80, disp: 4, app: 6, fb: 2), session: "s_burst")
                s.save(tasks)
            }
            tasks = tasks.updating(TaskUpdated(taskID: tid, state: "done", title: "Burst \(t)"), session: "s_burst", mode: "drive", now: monday + 5)
            s.save(tasks)
        }

        // Simulate app quit: flush synchronously persists the latest snapshot.
        s.flush()
        #expect(s.diskWriteCount <= 2)

        // Read back through a fresh HistoryStore instance (simulating relaunch).
        let reloaded = HistoryStore(url: s.url).load()
        #expect(reloaded.count == 50)
        #expect(reloaded.first?.id == "s_burst/50")
        #expect(reloaded.first?.state == "done")
        #expect(reloaded.first?.steps.count == 15)
        #expect(reloaded.first?.steps.last?.think == 80)
    }

    @Test func hugeHistoryRoundTripsThroughFlush() throws {
        let s = try store()
        defer { try? FileManager.default.removeItem(at: s.url) }

        let steps = (0..<40).map { i in
            Step(id: "c_\(i)", line: "click \(i) \(i)", text: "Clicked \(i)", status: .done, ok: true, via: "ax", see: 10, send: 5, think: 120, act: 8, app: 12, check: 7)
        }
        let records = (0..<200).map { i in
            TaskRecord(id: "s_big/\(i)", title: "Big task \(i)", state: "done", started: monday, ended: monday + 10, mode: "drive", steps: steps)
        }
        s.save(records)
        s.flush()

        let reloaded = HistoryStore(url: s.url).load()
        #expect(reloaded.count == 200)
        #expect(reloaded.allSatisfy { $0.steps.count == 40 })
        #expect(reloaded.first?.id == "s_big/0")
        #expect(reloaded.last?.id == "s_big/199")
    }

    @Test func debouncedSaveWritesLatestSnapshotWithoutExplicitFlush() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("skydrift-history-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let s = HistoryStore(url: url, debounce: 0.05)

        let first = [TaskRecord]().updating(task("active", "First"), session: "s_a", mode: "drive", now: monday)
        let second = first.updating(task("done", "Second"), session: "s_a", mode: "drive", now: monday + 2)
        s.save(first)
        s.save(second)

        try await Task.sleep(for: .milliseconds(200))
        #expect(s.diskWriteCount == 1)

        let reloaded = HistoryStore(url: url).load()
        #expect(reloaded.count == 1)
        #expect(reloaded.first?.title == "Second")
        #expect(reloaded.first?.state == "done")
    }

    @Test func clearSupersedesPendingDebouncedSave() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("skydrift-history-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let s = HistoryStore(url: url, debounce: 1.0)

        s.save([TaskRecord]().updating(task("done", "Keep"), session: "s_a", mode: "drive", now: monday))
        s.clear()

        let reloaded = HistoryStore(url: url).load()
        #expect(reloaded.isEmpty)
    }

    @Test func missingAndCorruptedHistoryFilesRecoverCleanly() throws {
        let missing = try store()
        defer { try? FileManager.default.removeItem(at: missing.url) }
        #expect(missing.load().isEmpty)

        let corrupt = try store("{not valid json")
        defer { try? FileManager.default.removeItem(at: corrupt.url) }
        #expect(corrupt.load().isEmpty)

        // Saving after corruption overwrites with valid JSON.
        corrupt.save([TaskRecord]().updating(task("done", "Recovered"), session: "s_a", mode: "drive", now: monday))
        corrupt.flush()
        let recovered = HistoryStore(url: corrupt.url).load()
        #expect(recovered.map(\.title) == ["Recovered"])
    }

    @Test func historyViewDayGroupingMatchesCalendarBoundaries() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let now = Date(timeIntervalSince1970: 1_700_050_000)  // midday UTC
        let todayStart = calendar.startOfDay(for: now)
        let yesterdayStart = calendar.date(byAdding: .day, value: -1, to: todayStart)!
        let tomorrowStart = calendar.date(byAdding: .day, value: 1, to: todayStart)!

        func record(_ id: String, at date: Date) -> TaskRecord {
            TaskRecord(id: id, title: id, state: "done", started: date, ended: date, mode: "drive")
        }

        let input = [
            record("future", at: tomorrowStart),
            record("today_late", at: tomorrowStart.addingTimeInterval(-1)),
            record("today_start", at: todayStart),
            record("yesterday_late", at: todayStart.addingTimeInterval(-1)),
            record("yesterday_start", at: yesterdayStart),
            record("earlier", at: yesterdayStart.addingTimeInterval(-1)),
        ]

        let grouped = HistoryView.groupByDay(input, now: now, calendar: calendar)
        #expect(grouped.map(\.0) == ["Today", "Yesterday", "Earlier"])
        #expect(grouped[0].1.map(\.id) == ["today_late", "today_start"])
        #expect(grouped[1].1.map(\.id) == ["yesterday_late", "yesterday_start"])
        #expect(grouped[2].1.map(\.id) == ["future", "earlier"])

        // Empty input produces no groups.
        #expect(HistoryView.groupByDay([], now: now, calendar: calendar).isEmpty)
    }
}
