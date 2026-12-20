import Testing
@testable import SkydriftClient
@testable import SkydriftCore

@Suite struct FreshCaptureRequestTests {
    final class Token {}

    @Test func aFreshCompleteSampleIsConsumedOnlyOnce() {
        let current = Token(), old = Token()
        let id = ObjectIdentifier(current), obsolete = ObjectIdentifier(old)
        var request = FreshCaptureRequest(stream: id, display: 2, afterHostTime: 100, deadline: 2)
        for (complete, stream, display, timestamp, clock) in [
            (false, id, UInt32(2), UInt64?(101), 1.5), // idle or missing frame status
            (true, id, 2, nil, 1.5),
            (true, id, 2, 99, 1.5),
            (true, id, 2, 100, 1.5), // exactly at the request isn't newer
            (true, id, 2, 110, 1.5), // future/mismatched clock values
            (true, obsolete, 2, 101, 1.5),
            (true, id, 1, 101, 1.5),
            (true, id, 2, 101, 2.0),
        ] {
            let accepted = request.take(complete: complete, stream: stream, display: display, displayTime: timestamp,
                                        hostNow: 109, now: clock)
            #expect(!accepted && !request.consumed)
        }
        let fresh = request.take(complete: true, stream: id, display: 2, displayTime: 101, hostNow: 109, now: 1.5)
        let duplicate = request.take(complete: true, stream: id, display: 2, displayTime: 102, hostNow: 109, now: 1.6)
        #expect(fresh && request.consumed && !duplicate)
    }

    @Test func onlyVisibleNativeOpenOutcomesRequestTheOptimization() {
        let app = Command.openApp(name: "Notes")
        let url = Command.openURL(url: "https://example.com", app: nil)
        let visible = ExecOutcome(ok: true, via: "workspace", observed: ["window_visible": "true"])
        let unconfirmed = ExecOutcome(ok: true, via: "workspace", observed: ["window_visible": "false"])
        let dryRun = ExecOutcome(ok: true, via: "dry-run", observed: ["window_visible": "true"])
        let failure = ExecOutcome(ok: false, via: "workspace", observed: ["window_visible": "true"])
        #expect(ClientSession.prefersFreshCapture(app, visible))
        #expect(ClientSession.prefersFreshCapture(url, visible))
        #expect(!ClientSession.prefersFreshCapture(.tile(layout: "main"), visible))
        #expect(!ClientSession.prefersFreshCapture(app, unconfirmed))
        #expect(!ClientSession.prefersFreshCapture(app, dryRun))
        #expect(!ClientSession.prefersFreshCapture(app, failure))
    }
}
