import Foundation
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

@Suite struct SpokenRunStopTests {
    @Test(arguments: ["stop", "STOP!", "hey, stop", "okay no", "no, open Notes instead", "open Calendar—no, wait", "click Search. Stop.", "open Notes no wait", "Hey OpenSkyDrive, stop", "Open Sky Drive no", "please stop now", "No, switch to Notes", "Open Notes, stop", "Hey OpenSkyDrive, scroll down; stop now",
                      "Click Search, no"])
    func acceptsInterruption(_ text: String) {
        #expect(SpokenRunStop.matches(text))
    }

    @MainActor @Test func hardStopDiscardsQueuedWork() {
        let session = ClientSession(config: SessionConfig())
        session.queue = [WireCommand(cmdID: "next", line: "press a", frameSeq: nil, mode: "dry-run")]
        session.voicePreviewDispatched = true
        #expect(!session.consumeSpokenStop("open Stopwatch"))
        #expect(session.consumeSpokenStop("No, wait", deliberate: true))
        #expect(session.stopped && session.queue.isEmpty && session.inFlight == nil)
        #expect(!session.voicePreviewDispatched && !session.consumeSpokenStop("stop"))
    }

    @MainActor @Test(arguments: [("stop, stop, stop", "stop, stop, stop, stop"), ("no no", "no no no")])
    func ambientRepetitionStopsOnlyAtTheThreshold(_ first: String, _ last: String) {
        let session = ClientSession(config: SessionConfig())
        session.voiceInterruptedRun = true
        #expect(!session.consumeSpokenPartialStop(first))
        #expect(session.consumeSpokenStop(first))
        #expect(!session.stopped)
        #expect(!session.consumeSpokenPartialStop("I said " + last))
        #expect(!session.stopped)
        #expect(session.consumeSpokenPartialStop(last))
        #expect(session.stopped)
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

    @Test(arguments: [("no, open Notes instead", "Notes"), ("NO open TextEdit instead.", "TextEdit"),
                      ("no, open Finder instead!", "Finder"), ("no, open Calculator instead", "Calculator"),
                      ("no, open Calendar instead?", "Calendar")])
    func acceptsOnlyTheExactAllowlistedReplacement(_ phrase: String, _ name: String) {
        #expect(SpokenRunStop.isLeadingNo(phrase))
        #expect(SpokenRunStop.correctionShortcut(phrase) == "open \(name)")
    }

    @Test(arguments: ["no", "no, stop", "no, open Notes", "no, open Safari instead",
                      "no, open Notes instead and type hello", "no, switch to Notes instead",
                      "no, open https://example.com instead", "write: no, open Notes instead"])
    func doesNotConvertOtherStopsIntoNewActions(_ phrase: String) {
        #expect(SpokenRunStop.correctionShortcut(phrase) == nil)
    }

    @Test(arguments: [("No, scroll up instead", "scroll up"), ("no scroll down instead.", "scroll down")])
    func acceptsOneLiteralScrollReplacement(_ phrase: String, _ command: String) {
        #expect(SpokenRunStop.isLeadingNo(phrase))
        #expect(SpokenRunStop.correctionShortcut(phrase) == command)
    }

    @MainActor @Test func advertisesOnlyTheNegotiatedCorrectionPath() throws {
        let session = ClientSession(config: SessionConfig())
        for (barrier, correction, expected) in [(true, true, true), (true, false, false), (false, true, false)] {
            let data: JSONValue = .object([
                "session": .string("fixture"),
                "stop_barrier": .bool(barrier),
                "voice_correction_shortcut": .bool(correction)
            ])
            session.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: data))
            #expect(session.supportsVoiceCorrectionShortcut == expected)
        }
    }

    private func protection() -> ProtectedSpokenCorrection {
        let display = DisplayGeometry(id: 3, x: 0, y: 0, widthPt: 100, heightPt: 100, scale: 1)
        return ProtectedSpokenCorrection(id: UUID(), utteranceID: 7, app: BoundApp(pid: 101, name: "Finder"),
                                         mapping: Mapping(shotW: 100, shotH: 100, display: display),
                                         frame: 10, stopID: "current-stop")
    }

    @Test func correctionRequiresTheSameDeliberateUtteranceAndUnambiguousNontextFocus() {
        var correction = protection()
        let button = FocusedElement(isTextField: false, role: "AXButton", title: "")
        let safe = VoiceContext(app: correction.app, focused: button, deliberate: true, utteranceID: 7)
        #expect(correction.accepts(safe))
        for invalid in [
            VoiceContext(app: correction.app, focused: button, deliberate: false, utteranceID: 7),
            VoiceContext(app: correction.app, focused: button, deliberate: true, utteranceID: 8),
            VoiceContext(app: BoundApp(pid: 102, name: "Finder"), focused: button, deliberate: true, utteranceID: 7),
            VoiceContext(app: correction.app, focused: .none, deliberate: true, utteranceID: 7),
            VoiceContext(app: correction.app, focused: .init(isTextField: true, role: "AXTextField", title: ""), deliberate: true, utteranceID: 7),
            VoiceContext(app: correction.app, focused: .init(isTextField: false, role: "AXSecureTextField", title: ""), deliberate: true, utteranceID: 7),
        ] { #expect(!correction.accepts(invalid)) }
        correction.receivedFinal = true
        #expect(!correction.accepts(safe))
    }

    @MainActor @Test func aMismatchedAckAndADisconnectedFinalNeverResumeInput() throws {
        let session = ClientSession(config: SessionConfig())
        session.userStop()
        let correction = protection()
        session.supportsStopBarrier = true
        session.spokenCorrection = correction
        session.stopBarrier.begin(id: correction.stopID)

        let mismatch = StopAck(stopID: "old-stop", generation: 100)
        session.handle(Envelope(type: EventType.stopAck, ts: 0, data: try JSONValue.from(mismatch)))
        #expect(session.spokenCorrection?.acknowledged == false && session.stopped)
        let ack = StopAck(stopID: correction.stopID, generation: 2)
        session.handle(Envelope(type: EventType.stopAck, ts: 0, data: try JSONValue.from(ack)))
        #expect(session.spokenCorrection?.acknowledged == true && session.stopped)

        let focus = FocusedElement(isTextField: false, role: "AXButton", title: "")
        let context = VoiceContext(app: correction.app, focused: focus, deliberate: true, utteranceID: 7)
        #expect(session.finishSpokenCorrection("no, open Notes instead", context: context))
        #expect(session.spokenCorrection == nil && session.stopped)
    }

    @MainActor @Test(arguments: ["No.", "Stop now"])
    func plainStopEndsTheProtectedUtteranceWithoutCreatingAnotherStop(_ words: String) {
        let session = ClientSession(config: SessionConfig())
        session.userStop()
        let correction = protection()
        session.spokenCorrection = correction
        session.stopBarrier.begin(id: correction.stopID)
        var stoppedEvents = 0
        var micClosed = false
        session.events.stopped = { stoppedEvents += 1 }
        session.stopVoice = { micClosed = true }
        let focus = FocusedElement(isTextField: false, role: "AXButton", title: "")
        let context = VoiceContext(app: correction.app, focused: focus, deliberate: true, utteranceID: correction.utteranceID)
        #expect(session.finishSpokenCorrection(words, context: context))
        #expect(session.stopped && session.spokenCorrection == nil && micClosed)
        #expect(session.stopBarrier.pendingID == correction.stopID && stoppedEvents == 0)
    }

    @Test(arguments: ["Hey OpenSkyDrive, stop", "taking notes. Skydrift no", "Open Sky Drive, stop now!"])
    func longAudioTailRequiresExplicitAddressForStop(_ phrase: String) {
        #expect(SpokenRunStop.isAddressedAbort(phrase))
    }

    @Test(arguments: ["no", "stop", "stop by later", "I said stop", "OpenSkyDrive, stop by later",
                      "OpenSkyDrive, no problem", "OpenSkyDrive, open Notes"])
    func anUnaddressedLongAudioTailCannotStopOrSteer(_ phrase: String) {
        #expect(!SpokenRunStop.isAddressedAbort(phrase))
    }

    @Test(arguments: ["open Stopwatch", "write no", "type yes, no, or maybe", "write this: no thanks", "type stop in the box", "search for \"no time to stop\"", "not now", "nothing", "hey OpenSkyDrive, open Notes", "No problem, see you at five", "Stop by the store later", "type hello. No worries", "type 1, stop, 3", "write a story, no", "open Notes, no problem"])
    func doesNotTreatOrdinaryWordsAsAStop(_ text: String) {
        #expect(!SpokenRunStop.matches(text))
    }
}
