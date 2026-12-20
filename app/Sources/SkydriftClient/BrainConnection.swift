import Foundation
import SkydriftCore

/// One WebSocket to the brain (`/v1/session`). Text frames are JSON
/// envelopes, binary frames are media. Callbacks arrive on the main queue.
public final class BrainConnection: NSObject, URLSessionWebSocketDelegate {
    public let url: URL
    /// Bearer token of a brain this app started.
    let token: String?
    public var onEvent: ((Envelope) -> Void)?
    public var onMedia: ((MediaFrame) -> Void)?
    public var onOpen: (() -> Void)?
    public var onClose: ((String) -> Void)?
    var task: URLSessionWebSocketTask?
    lazy var session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
    public private(set) var isOpen = false
    public private(set) var sentFrames = 0
    public private(set) var sentEvents = 0

    public init(url: URL, token: String? = nil) {
        self.url = url
        self.token = token
    }

    /// The WebSocket upgrade request. The token never leaves this Mac unencrypted.
    var request: URLRequest {
        var r = URLRequest(url: url)
        if let token, !token.isEmpty, url.scheme == "wss" || BrainLaunch.localEndpoint(url.absoluteString) != nil {
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return r
    }

    public func connect() {
        let t = session.webSocketTask(with: request)
        t.maximumMessageSize = 16 << 20
        task = t
        t.resume()
        receive()
    }

    public func close() {
        task?.cancel(with: .normalClosure, reason: nil)
        isOpen = false
    }

    public func send(_ env: Envelope) {
        guard let text = try? env.encoded() else { return }
        sentEvents += 1
        task?.send(.string(text)) { [weak self] err in
            if let err { self?.closed("send failed: \(err.localizedDescription)") }
        }
    }

    public func send(media: MediaFrame) {
        sentFrames += 1
        task?.send(.data(media.encoded())) { [weak self] err in
            if let err { self?.closed("send failed: \(err.localizedDescription)") }
        }
    }

    /// Hand off a JPEG and its metadata as an ordered pair on the same socket.
    /// A capture slot is not released until both messages have finished.
    /// Ctrl/Stop, state and audio use the ordinary send path.
    func sendCapture(_ frame: MediaFrame, metadata: Envelope, completed: @escaping (Bool) -> Void) {
        guard let socket = task, let text = try? metadata.encoded() else {
            completed(false)
            return
        }
        final class Result: @unchecked Sendable {
            let lock = NSLock()
            private var error: Error?
            func record(_ value: Error?) {
                guard let value else { return }
                lock.lock()
                if error == nil { error = value }
                lock.unlock()
            }
            func failure() -> Error? {
                lock.lock()
                defer { lock.unlock() }
                return error
            }
        }
        let result = Result()
        let group = DispatchGroup()
        sentFrames += 1
        sentEvents += 1
        group.enter()
        socket.send(.data(frame.encoded())) { error in
            result.record(error)
            group.leave()
        }
        group.enter()
        socket.send(.string(text)) { error in
            result.record(error)
            group.leave()
        }
        group.notify(queue: .main) { [weak self, weak socket] in
            guard let self, let socket, self.task === socket else {
                completed(false)
                return
            }
            if let error = result.failure() {
                self.closed("send failed: \(error.localizedDescription)")
                completed(false)
            } else {
                completed(true)
            }
        }
    }

    func receive() {
        task?.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let e):
                self.closed(e.localizedDescription)
            case .success(let msg):
                if case .string(let s) = msg, let env = try? Envelope.decode(s) {
                    DispatchQueue.main.async { self.onEvent?(env) }
                } else if case .data(let d) = msg, let m = try? MediaFrame.decode(d) {
                    DispatchQueue.main.async { self.onMedia?(m) }
                }
                self.receive()
            }
        }
    }

    func closed(_ why: String) {
        guard isOpen || task != nil else { return }
        isOpen = false
        task = nil
        DispatchQueue.main.async { self.onClose?(why) }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        isOpen = true
        DispatchQueue.main.async { self.onOpen?() }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    {
        let r = reason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        closed("closed (\(closeCode.rawValue))\(r.isEmpty ? "" : ": " + r)")
    }
}
