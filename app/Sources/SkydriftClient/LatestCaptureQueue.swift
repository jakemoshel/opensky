/// One in-flight capture, plus at most the freshest waiting capture. Session
/// code owns this on the main queue; speech and control never enter this queue.
struct LatestCaptureQueue<Frame> {
    private(set) var sending = false
    struct Ready {
        var frame: Frame
        var coalesced: Bool
    }

    private(set) var pending: Ready?

    mutating func offer(_ frame: Frame) -> Ready? {
        if sending {
            pending = Ready(frame: frame, coalesced: pending != nil)
            return nil
        }
        sending = true
        return Ready(frame: frame, coalesced: false)
    }

    /// Finish the in-flight pair and, if available, start the latest waiting pair.
    mutating func completed() -> Ready? {
        guard sending else { return nil }
        defer { pending = nil }
        sending = pending != nil
        return pending
    }

    mutating func reset() {
        pending = nil
        sending = false
    }
}
