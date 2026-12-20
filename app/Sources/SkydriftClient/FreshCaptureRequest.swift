/// Eligibility for one earlier publication of an existing screen-stream frame.
/// Times use WindowServer's host clock for ordering and the session clock for
/// the bounded wait. This never fetches or stores pixels.
struct FreshCaptureRequest {
    let stream: ObjectIdentifier
    let display: UInt32
    let afterHostTime: UInt64
    let deadline: Double
    private(set) var consumed = false

    mutating func take(complete: Bool, stream: ObjectIdentifier, display: UInt32,
                       displayTime: UInt64?, hostNow: UInt64, now: Double) -> Bool {
        guard !consumed, now < deadline, complete, stream == self.stream, display == self.display,
              let displayTime, displayTime > afterHostTime, displayTime <= hostNow else { return false }
        consumed = true
        return true
    }
}
