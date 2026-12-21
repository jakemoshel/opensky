import Foundation
import SkydriftCore

/// What a local decision server says about itself at `GET /health`.
public enum DecisionHealth: Equatable, Sendable {
    /// It answers, with the name of its model when it gives one.
    case running(model: String?)
    case notRunning
    /// The server started and is still loading its model.
    case starting
    /// macOS does not let the app ask: plain http to another network. The brain
    /// is not bound by that rule, so the server may well run.
    case unknown

    /// The whole answer must arrive within this many seconds.
    static let timeout = 2.0

    private static let network: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        return URLSession(configuration: config)
    }()

    /// Where to ask. Reads `server` as the brain does: its options and a
    /// trailing `/v1/systemone` are not part of the base address. Nil for
    /// anything but an http(s) address without a password.
    public static func url(for server: String) -> URL? {
        guard let text = DecisionModel.serverURL(server), var parts = URLComponents(string: text),
              parts.user == nil, parts.password == nil else { return nil }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        for end in ["/systemone", "/v1"] where path.hasSuffix(end) { path.removeLast(end.count) }
        parts.percentEncodedPath = path + "/health"
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    /// A 503 with a loading status means the server is warming up.
    init(status: Int, body: Data, requiresLoadedModel: Bool = false) {
        let reply = try? JSONDecoder().decode(JSONValue.self, from: body)
        if status == 503, reply?["status"]?.string == "loading" {
            self = .starting
            return
        }
        guard status == 200 else {
            self = .notRunning
            return
        }
        let key = requiresLoadedModel ? "loaded_model" : "model"
        let model = reply?[key]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        if requiresLoadedModel, model?.isEmpty != false {
            self = .notRunning
            return
        }
        self = .running(model: model?.isEmpty == false ? model : nil)
    }

    init(error: Error) {
        self = (error as? URLError)?.code == .appTransportSecurityRequiresSecureConnection ? .unknown : .notRunning
    }

    /// Runs off the main thread, stops when its task is cancelled, never throws.
    public static func check(_ server: String, requiresLoadedModel: Bool = false) async -> DecisionHealth {
        guard let url = url(for: server) else { return .notRunning }
        do {
            let (body, response) = try await network.data(from: url)
            return DecisionHealth(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: body, requiresLoadedModel: requiresLoadedModel)
        } catch {
            return DecisionHealth(error: error)
        }
    }
}
