import Foundation
import SkydriftCore

/// The local stop executes immediately. This barrier only fences later work
/// until the brain confirms it drained the old request.
struct StopBarrier {
    private(set) var pendingID: String?
    private(set) var floor: Int?

    mutating func begin(id: String = UUID().uuidString.lowercased()) {
        pendingID = id
    }

    mutating func acknowledge(_ ack: StopAck) -> Bool {
        guard pendingID == ack.stop_id, ack.generation >= (floor ?? 0) else { return false }
        pendingID = nil
        floor = ack.generation
        return true
    }

    func acceptsAction(_ value: JSONValue?) -> Bool {
        guard case .number(let number)? = value else { return accepts(nil) }
        return accepts(number)
    }

    func accepts(_ generation: Double?) -> Bool {
        guard pendingID == nil else { return false }
        guard let floor else { return true }  // no fence installed, including older brains
        guard let generation, generation.isFinite, generation >= Double(floor),
              generation <= Double(9_007_199_254_740_991), generation.rounded() == generation else { return false }
        return true
    }
}
