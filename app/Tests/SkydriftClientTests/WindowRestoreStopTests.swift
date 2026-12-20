import Testing
@testable import SkydriftClient

@Suite struct WindowRestoreStopTests {
    @Test(arguments: [0, 1, 2, 3, 4])
    func stoppedRestoreCannotIssueAdditionalWindowMutations(_ stopAfter: Int) {
        var issued: [String] = []
        let completed = Executor.issueWindowRestore(
            cancelled: { issued.count >= stopAfter },
            unminimize: { issued.append("unminimize") },
            raise: { issued.append("raise") },
            frontmost: { issued.append("frontmost") }
        )
        let possible = ["unminimize", "raise", "frontmost"]
        #expect(issued == Array(possible.prefix(stopAfter)))
        #expect(completed == (stopAfter > possible.count))
    }
}
