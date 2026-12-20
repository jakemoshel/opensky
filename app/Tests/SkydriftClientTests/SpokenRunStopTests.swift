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

    @Test(arguments: ["open Stopwatch", "write no", "type yes, no, or maybe", "write this: no thanks", "type stop in the box", "search for \"no time to stop\"", "not now", "nothing", "hey OpenSkyDrive, open Notes", "No problem, see you at five", "Stop by the store later", "type hello. No worries"])
    func doesNotTreatOrdinaryWordsAsAStop(_ text: String) {
        #expect(!SpokenRunStop.matches(text))
    }
}
