import Foundation
import SkydriftCore

/// One WebSocket to the brain (`/v1/session`). Text frames are JSON
/// envelopes, binary frames are media. Callbacks arrive on the main queue.
public final class BrainConnection: NSObject, URLSessionWebSocketDelegate {
    public let url: URL
    /// Bearer token of a brain this app started.
    let token: String?
    public var onEvent: ((Envelope) -> Void)?
    public var onIncoming: ((IncomingEnvelope) -> Void)?
    public var onMedia: ((MediaFrame) -> Void)?
    public var onOpen: (() -> Void)?
    public var onClose: ((String) -> Void)?
    var task: URLSessionWebSocketTask?
    var session: URLSession?
    public private(set) var isOpen = false
    public private(set) var sentFrames = 0
    public private(set) var sentEvents = 0

    public init(url: URL, token: String? = nil) {
        self.url = url
        self.token = token
    }

    private func invalidateSession() {
        let current = session
        session = nil
        current?.invalidateAndCancel()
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
        let previous = task
        task = nil
        isOpen = false
        previous?.cancel(with: .goingAway, reason: nil)
        invalidateSession()

        let s = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        session = s
        let t = s.webSocketTask(with: request)
        t.maximumMessageSize = 16 << 20
        task = t
        t.resume()
        receive(on: t)
    }

    public func close() {
        let socket = task
        task = nil
        isOpen = false
        socket?.cancel(with: .normalClosure, reason: nil)
        invalidateSession()
    }

    public func send(_ env: Envelope) {
        guard let socket = task, let text = try? env.encoded() else { return }
        sendEncoded(text, on: socket)
    }

    public func send<T: Encodable>(_ env: TypedEnvelope<T>) {
        guard let socket = task, let text = try? env.encoded() else { return }
        sendEncoded(text, on: socket)
    }

    private func sendEncoded(_ text: String, on socket: URLSessionWebSocketTask) {
        sentEvents += 1
        socket.send(.string(text)) { [weak self, weak socket] error in
            if let socket, let error { self?.reportClose("send failed: \(error.localizedDescription)", socket: socket) }
        }
    }

    public func send(media: MediaFrame) {
        guard let socket = task else { return }
        sentFrames += 1
        socket.send(.data(media.encoded())) { [weak self, weak socket] error in
            if let socket, let error { self?.reportClose("send failed: \(error.localizedDescription)", socket: socket) }
        }
    }

    /// Hand off a JPEG and its metadata as an ordered pair on the same socket.
    /// A capture slot is not released until both messages have finished.
    /// Ctrl/Stop, state and audio use the ordinary send path.
    @discardableResult
    func sendCapture(_ frame: MediaFrame, metadata: Envelope, completed: @escaping (Bool) -> Void) -> Bool {
        guard let socket = task, let text = try? metadata.encoded() else { return false }
        return sendCaptureEncoded(frame, text: text, on: socket, completed: completed)
    }

    @discardableResult
    func sendCapture<T: Encodable>(_ frame: MediaFrame, metadata: TypedEnvelope<T>, completed: @escaping (Bool) -> Void) -> Bool {
        guard let socket = task, let text = try? metadata.encoded() else { return false }
        return sendCaptureEncoded(frame, text: text, on: socket, completed: completed)
    }

    private func sendCaptureEncoded(_ frame: MediaFrame, text: String, on socket: URLSessionWebSocketTask, completed: @escaping (Bool) -> Void) -> Bool {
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
        return true
    }

    private func receive(on socket: URLSessionWebSocketTask) {
        socket.receive { [weak self, weak socket] result in
            guard let self, let socket else { return }
            switch result {
            case .failure(let error):
                self.reportClose(error.localizedDescription, socket: socket)
            case .success(let message):
                let decoded: Inbound?
                switch message {
                case .string(let string):
                    decoded = (try? IncomingEnvelope.decode(string)).map(Inbound.incoming)
                case .data(let data):
                    decoded = (try? MediaFrame.decode(data)).map(Inbound.media)
                @unknown default:
                    decoded = nil
                }
                DispatchQueue.main.async { [weak self, weak socket] in
                    guard let self, let socket, self.task === socket else { return }
                    if case .incoming(let incoming)? = decoded {
                        self.onIncoming?(incoming)
                        if let onEvent = self.onEvent, let event = try? incoming.envelope() {
                            onEvent(event)
                        }
                    }
                    if case .media(let media)? = decoded { self.onMedia?(media) }
                    // A callback may close or replace this socket. Never start
                    // a second receive loop on the replacement.
                    if self.task === socket { self.receive(on: socket) }
                }
            }
        }
    }

    private enum Inbound {
        case incoming(IncomingEnvelope)
        case media(MediaFrame)
    }

    private func reportClose(_ why: String, socket: URLSessionWebSocketTask) {
        DispatchQueue.main.async { [weak self, weak socket] in
            guard let self, let socket, self.task === socket else { return }
            self.closed(why)
        }
    }

    /// Call only on the main queue after checking socket ownership.
    private func closed(_ why: String) {
        guard let socket = task else { return }
        isOpen = false
        task = nil
        socket.cancel(with: .goingAway, reason: nil)
        invalidateSession()
        onClose?(why)
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        DispatchQueue.main.async { [weak self, weak webSocketTask] in
            guard let self, let webSocketTask, self.task === webSocketTask else { return }
            self.isOpen = true
            self.onOpen?()
        }
    }

    public func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                           didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    {
        let r = reason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        reportClose("closed (\(closeCode.rawValue))\(r.isEmpty ? "" : ": " + r)", socket: webSocketTask)
    }
}
