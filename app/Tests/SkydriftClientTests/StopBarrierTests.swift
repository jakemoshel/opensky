import Testing
@testable import SkydriftClient
@testable import SkydriftCore

@Suite struct StopBarrierTests {
    @Test func legacySessionHasNoWireFence() {
        let fence = StopBarrier()
        #expect(fence.accepts(nil))
    }

    @Test func exactAckIsRequiredAndRejectsOlderActions() {
        var fence = StopBarrier()
        fence.begin(id: "stop_one")
        #expect(!fence.accepts(999))
        let acknowledged1 = fence.acknowledge(StopAck(stopID: "different", generation: 20))
        #expect(!acknowledged1)
        let acknowledged2 = fence.acknowledge(StopAck(stopID: "stop_one", generation: -1))
        #expect(!acknowledged2)
        let acknowledged3 = fence.acknowledge(StopAck(stopID: "stop_one", generation: 20))
        #expect(acknowledged3)
        #expect(!fence.accepts(nil) && !fence.accepts(19) && !fence.accepts(20.5))
        #expect(!fence.accepts(.infinity))
        #expect(fence.accepts(20) && fence.accepts(21))
        #expect(!fence.acceptsAction(.string("21")) && fence.acceptsAction(.number(21)))
        let acknowledged4 = fence.acknowledge(StopAck(stopID: "stop_one", generation: 100))
        #expect(!acknowledged4)
    }

    @MainActor @Test func staleCommandsAndConfirmationsCannotCrossAnAcknowledgedStop() throws {
        var config = SessionConfig()
        config.autoConfirm = true
        let session = ClientSession(config: config)
        session.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: ["session": "s", "stop_barrier": true]))
        session.userStop()
        session.stopBarrier.begin(id: "stop_test")
        session.resumeInput()
        #expect(session.stopped)
        let ack = StopAck(stopID: "stop_test", generation: 7)
        session.handle(Envelope(type: EventType.stopAck, ts: 0, data: try JSONValue.from(ack)))
        session.resumeInput()
        #expect(!session.stopped)
        var logged: [String] = []
        var processed: [String] = []
        session.events.log = { logged.append($0) }
        session.events.commandDone = { command, _ in processed.append(command.cmd_id) }
        let confirmation: JSONValue = ["confirm_id": "stale", "summary": "An old prompt", "countdown_s": 5, "action_generation": 6]
        session.handle(Envelope(type: EventType.confirmRequest, ts: 0, data: confirmation))
        let stale: JSONValue = ["action_generation": 6, "cmds": [["cmd_id": "old", "line": "press a", "mode": "dry-run"]]]
        session.handle(Envelope(type: EventType.commands, ts: 0, data: stale))
        #expect(logged.isEmpty && processed.isEmpty && session.queue.isEmpty)
    }

    @MainActor @Test func pendingSteerPreventsApprovalAndOldOverlaysButPreservesHistory() throws {
        let overlay = OverlayController()
        let session = ClientSession(config: SessionConfig(), overlay: overlay)
        var heard: [String] = []
        var safety: [String] = []
        var history: [String] = []
        session.events.say = { heard.append($0) }
        session.events.safety = { event, _ in safety.append(event.cmd_id) }
        session.events.task = { task in history.append(task.task_id) }
        #expect(session.canApproveConfirmation(true))

        session.stopBarrier.begin(id: "steer")
        #expect(!session.stopped && !session.canApproveConfirmation(true))
        session.handle(Envelope(type: EventType.say, ts: 0, data: ["text": "old reply"]))
        session.handle(Envelope(type: EventType.safetyFinished, ts: 0, data: ["cmd_id": "old", "outcome": "block"]))
        session.handle(Envelope(type: EventType.taskUpdated, ts: 0,
                                data: try JSONValue.from(TaskUpdated(taskID: "old", state: "done", title: "Old task"))))
        #expect(heard.isEmpty && safety.isEmpty && overlay.model.state == .idle)
        #expect(history == ["old"])
    }

    @Test func aSecondStopSupersedesTheFirstAck() {
        var fence = StopBarrier()
        fence.begin(id: "old")
        fence.begin(id: "new")
        let acknowledged5 = fence.acknowledge(StopAck(stopID: "old", generation: 5))
        #expect(!acknowledged5)
        #expect(!fence.accepts(9))
        let acknowledged6 = fence.acknowledge(StopAck(stopID: "new", generation: 10))
        #expect(acknowledged6)
        #expect(!fence.accepts(9))
        fence.begin(id: "last")
        let acknowledged7 = fence.acknowledge(StopAck(stopID: "last", generation: 8))
        #expect(!acknowledged7)
        let acknowledged8 = fence.acknowledge(StopAck(stopID: "last", generation: 11))
        #expect(acknowledged8)
        #expect(!fence.accepts(10) && fence.accepts(11))
    }
}
