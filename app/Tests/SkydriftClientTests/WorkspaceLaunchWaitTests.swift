import Foundation
import Testing
@testable import SkydriftClient

@Suite struct WorkspaceLaunchWaitTests {
    @Test func immediateReplyDoesNotWaitForTheNextPoll() {
        let result = AppCatalog.waitForLaunch(poll: .seconds(5), cancelled: { false }) { reply in
            reply(.success(101))
        }
        #expect(result == .success(101))
    }

    @Test func cancelWhileWaitingIgnoresALateReplyAndDoesNotPinFreshWork() {
        var checks = 0
        var late: AppCatalog.LaunchReply?
        let result = AppCatalog.waitForLaunch(poll: .nanoseconds(0), cancelled: {
            checks += 1
            return checks >= 3
        }, request: { late = $0 })

        #expect(checks == 3 && result == .failure(.cancelled))
        late?(.success(101)) // The already-issued OS request could still finish.
        let next = AppCatalog.waitForLaunch(cancelled: { false }) { $0(.success(202)) }
        #expect(next == .success(202))
    }

    @Test func cancellationBeforeSubmittingDoesNotPostARequest() {
        let result = AppCatalog.waitForLaunch(cancelled: { true }) { _ in
            Issue.record("a cancelled launch should not be submitted")
        }
        #expect(result == .failure(.cancelled))
    }

    @Test func noCallbackTimesOutAndCallbackFailureIsPreserved() {
        var late: AppCatalog.LaunchReply?
        let timedOut = AppCatalog.waitForLaunch(timeout: .nanoseconds(0), cancelled: { false }) { reply in
            late = reply
        }
        #expect(timedOut == .failure(.timedOut))
        late?(.success(101))
        let failed = AppCatalog.waitForLaunch(cancelled: { false }) { $0(.failure(.failed)) }
        #expect(failed == .failure(.failed))
    }
}
