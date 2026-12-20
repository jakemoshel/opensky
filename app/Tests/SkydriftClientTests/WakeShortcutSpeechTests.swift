import Foundation
import Testing
@testable import SkydriftClient
@testable import SkydriftCore

@Suite struct WakeShortcutSpeechTests {
    @Test func matchesOnlyExplicitCompleteSafeCommands() {
        #expect(WakeShortcutSpeech.candidate("Hey OpenSkyDrive, open Notes.") == "open notes")
        #expect(WakeShortcutSpeech.candidate("Okay Open Sky Drive: scroll down") == "scroll down")
        #expect(WakeShortcutSpeech.candidate("Hi Skydrift, open Calendar") == "open calendar")
        for ordinary in [
            "scroll down", "tell OpenSkyDrive to scroll down", "hey OpenSkyDriver scroll down",
            "hey OpenSkyDrive send this", "hey OpenSkyDrive open Notes and type hi",
            "hey OpenSkyDrive don't open Notes", "hey OpenSkyDrive open the only tab",
            "hey OpenSkyDrive open", "hey OpenSkyDrive scroll",
        ] {
            #expect(WakeShortcutSpeech.candidate(ordinary) == nil)
        }
    }

    @MainActor @Test func dispatchesOnlyAfterStableTextAndBeforeTheFinal() async {
        struct WakeTranscriber: SpeechTranscribing {
            func transcribe(_ samples: [Float]) async -> String { "Hey OpenSkyDrive, open Notes" }
        }
        let fakes = VoiceEngineTests()
        let engine = fakes.engine(loader: { _, _, _ in
            VoiceModels(detector: VoiceEngineTests.FakeDetector(), transcriber: WakeTranscriber())
        })
        engine.mode = .handsFree
        engine.boundApp = { BoundApp(pid: 88, name: "Finder") }
        engine.focusedElement = { _ in .none }
        engine.wakeShortcutsAvailable = { true }
        var observationStarted = false
        engine.prefetchAX = { _ in observationStarted = true; return nil }
        var partials = 0
        var previews: [Int] = []
        var finalID: Int?
        engine.onPartial = { _ in partials += 1 }
        engine.onWakeShortcutPreview = { _, _, _, id in previews.append(id); return true }
        engine.onTranscript = { _, context, _ in finalID = context.utteranceID }
        engine.keyDown()
        await fakes.wait("listening") { engine.state == .listening }
        fakes.say(Array(repeating: fakes.loud, count: 3))
        await fakes.wait("first partial") { partials == 1 }
        #expect(observationStarted && previews.isEmpty && finalID == nil)
        fakes.say([fakes.loud])
        await fakes.wait("stable wake") { previews.count == 1 }
        #expect(finalID == nil && engine.state == .hearing)
        fakes.say([fakes.quiet, fakes.quiet])
        await fakes.wait("final") { finalID != nil }
        #expect(previews.first == finalID && previews.count == 1)
        engine.turnOff()
    }
}
