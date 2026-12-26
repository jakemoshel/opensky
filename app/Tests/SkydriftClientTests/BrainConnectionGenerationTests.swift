import Foundation
import Testing
@testable import SkydriftClient

@Suite struct BrainConnectionGenerationTests {
    @MainActor @Test func callbacksFromAReplacedSocketDoNotOpenOrCloseTheCurrentOne() async throws {
        let url = try #require(URL(string: "ws://127.0.0.1:8765/v1/session"))
        let connection = BrainConnection(url: url)
        // These tasks are never resumed. Drive the delegate without a network.
        let old = URLSession.shared.webSocketTask(with: url)
        let current = URLSession.shared.webSocketTask(with: url)
        connection.task = current
        var opened = 0
        var closed = 0
        connection.onOpen = { opened += 1 }
        connection.onClose = { _ in closed += 1 }

        connection.urlSession(.shared, webSocketTask: old, didOpenWithProtocol: nil)
        connection.urlSession(.shared, webSocketTask: old, didCloseWith: .goingAway, reason: nil)
        connection.urlSession(.shared, webSocketTask: current, didOpenWithProtocol: nil)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }

        #expect(opened == 1 && closed == 0)
        #expect(connection.isOpen && connection.task === current)

        connection.urlSession(.shared, webSocketTask: current, didCloseWith: .normalClosure, reason: nil)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(closed == 1 && !connection.isOpen && connection.task == nil && connection.session == nil)
    }

    @Test func hundredReconnectCyclesDeallocateEveryBrainConnection() throws {
        final class WeakBox {
            weak var value: BrainConnection?
            init(_ value: BrainConnection) { self.value = value }
        }
        let url = try #require(URL(string: "ws://127.0.0.1:1/v1/session"))
        var boxes: [WeakBox] = []
        boxes.reserveCapacity(100)
        for _ in 0..<100 {
            autoreleasepool {
                let connection = BrainConnection(url: url)
                boxes.append(WeakBox(connection))
                connection.connect()
                connection.close()
            }
        }
        let deadline = Date().addingTimeInterval(2)
        while boxes.contains(where: { $0.value != nil }), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let leaked = boxes.filter { $0.value != nil }.count
        #expect(leaked == 0)
    }
}
