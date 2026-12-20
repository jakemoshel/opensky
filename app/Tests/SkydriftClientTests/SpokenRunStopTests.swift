import Testing
@testable import SkydriftClient
@testable import SkydriftCore

@Suite struct SpokenRunStopTests {
    @Test(arguments: ["stop", "STOP!", "hey, stop", "okay no", "no, open Notes instead", "open Calendar—no, wait", "click Search. Stop.", "open Notes no wait", "Hey OpenSkyDrive, stop", "Open Sky Drive no", "please stop now", "No, switch to Notes"])
    func acceptsInterruption(_ text: String) {
        #expect(SpokenRunStop.matches(text))
    }

    @MainActor @Test func hardStopDiscardsQueuedWork() {
        let session = ClientSession(config: SessionConfig())
        session.queue = [WireCommand(cmdID: "next", line: "press a", frameSeq: nil, mode: "dry-run")]
        session.voicePreviewDispatched = true
        #expect(!session.consumeSpokenStop("open Stopwatch"))
        #expect(session.consumeSpokenStop("No, wait"))
        #expect(session.stopped && session.queue.isEmpty && session.inFlight == nil)
        #expect(!session.voicePreviewDispatched && !session.consumeSpokenStop("stop"))
    }

    @MainActor @Test func stopWhileAnOlderRunIsAlreadyPausing() {
        let session = ClientSession(config: SessionConfig())
        #expect(!session.consumeSpokenStop("no"))
        // Hold-to-talk can pause a run before the recognizer sees the word.
        session.voiceInterruptedRun = true
        #expect(session.consumeSpokenStop("Hey OpenSkyDrive, stop"))
        #expect(session.stopped && !session.voiceInterruptedRun)
    }

    @MainActor @Test func lateEventsCannotReopenWorkOrApproveWhileStopped() throws {
        var config = SessionConfig()
        config.autoConfirm = true
        let session = ClientSession(config: config)
        var labels: [String] = []
        var logged: [String] = []
        var commands: [String] = []
        session.events.label = { labels.append($0.label) }
        session.events.log = { logged.append($0) }
        session.events.commandDone = { cmd, _ in commands.append(cmd.cmd_id) }
        session.userStop()

        let label = LabelUpdated(label: "Working", detail: "Old action")
        session.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: try JSONValue.from(label)))
        let command = WireCommand(cmdID: "old", line: "press a", frameSeq: nil, mode: "dry-run")
        let batch = CommandsEvent(cmds: [command])
        session.handle(Envelope(type: EventType.commands, ts: 0, data: try JSONValue.from(batch)))
        let confirmation = ConfirmRequest(confirmID: "old-confirm", cmdID: "old", summary: "Old approval", countdown: 2)
        session.handle(Envelope(type: EventType.confirmRequest, ts: 0, data: try JSONValue.from(confirmation)))

        #expect(session.stopped && !session.working && session.queue.isEmpty)
        #expect(labels.isEmpty && commands.isEmpty)
        #expect(!logged.contains { $0.contains("approved without asking") })
    }

    @Test(arguments: ["open Stopwatch", "write no", "type yes, no, or maybe", "write this: no thanks", "type stop in the box", "search for \"no time to stop\"", "not now", "nothing", "hey OpenSkyDrive, open Notes", "No problem, see you at five", "Stop by the store later", "type hello. No worries"])
    func doesNotTreatOrdinaryWordsAsAStop(_ text: String) {
        #expect(!SpokenRunStop.matches(text))
    }
}
