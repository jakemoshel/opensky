import SkydriftCore
import Testing
@testable import SkydriftClient

@Suite struct LatestCaptureQueueTests {
    @Test func nativeCaptureOptInLeavesOtherClientCapabilitiesUnchanged() {
        let legacy = SessionCreate(displays: [], mode: .background, inputBackend: "pid-events")
        #expect(legacy.capabilities?.contains("paired_frame_meta") == false)
        #expect(ClientSession.sessionCapabilities.contains("paired_frame_meta"))
        #expect(ClientSession.sessionCapabilities.contains("stop_barrier"))
    }

    @Test func keepsOnlyTheNewestCaptureWhileAFrameIsBeingSent() {
        var queue = LatestCaptureQueue<Int>()
        let first = queue.offer(1)
        let superseded = queue.offer(2)
        let deferred = queue.offer(3)
        #expect(first?.frame == 1 && first?.coalesced == false)
        #expect(superseded == nil && deferred == nil)
        #expect(queue.pending?.coalesced == true)
        #expect(queue.sending)

        let next = queue.completed()
        let empty = queue.completed()
        #expect(next?.frame == 3 && next?.coalesced == true && empty == nil)
        #expect(!queue.sending)
    }

    @Test func aClosedConnectionDropsItsWaitingFrame() {
        var queue = LatestCaptureQueue<Int>()
        _ = queue.offer(1)
        _ = queue.offer(2)
        queue.reset()

        let staleCompletion = queue.completed()
        let newConnection = queue.offer(3)
        #expect(staleCompletion == nil && newConnection?.frame == 3 && newConnection?.coalesced == false)
    }

    @Test func droppedChangeCannotTurnTheNewestHeartbeatIntoSafeOldCoordinates() throws {
        var queue = LatestCaptureQueue<[Int]>()
        _ = queue.offer([])
        var history = FrameHistory(staleMs: 10)
        history.record(seq: 10, ts: 0, changedRect: [])
        _ = queue.offer([10, 10, 30, 30])
        _ = queue.offer([])
        let held = try #require(queue.pending)
        let heldChange = FrameHistory.Entry(seq: 11, ts: 0.1, changedRect: held.coalesced ? nil : held.frame)
        #expect(history.isStale(seq: 10, now: 0.2, point: (20, 20), radius: 0, pending: heldChange))
        let completed = queue.completed()
        let sent = try #require(completed)
        history.record(seq: 11, ts: 0.1, changedRect: sent.coalesced ? nil : sent.frame)
        #expect(history.isStale(seq: 10, now: 0.2, point: (20, 20), radius: 0))
    }

    @Test func oneWaitingHeartbeatRetainsItsPreciseDamage() throws {
        var queue = LatestCaptureQueue<[Int]>()
        _ = queue.offer([])
        _ = queue.offer([])
        let held = try #require(queue.pending)
        #expect(!held.coalesced)
        var history = FrameHistory(staleMs: 10)
        history.record(seq: 10, ts: 0, changedRect: [])
        let heldChange = FrameHistory.Entry(seq: 11, ts: 0.1, changedRect: held.coalesced ? nil : held.frame)
        #expect(!history.isStale(seq: 10, now: 0.2, point: (20, 20), radius: 0, pending: heldChange))
    }
}
