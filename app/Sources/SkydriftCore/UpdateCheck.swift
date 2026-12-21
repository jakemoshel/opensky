import Foundation

public enum UpdateCheck {
    public static let releasesPage = URL(string: "https://github.com/jakemoshel/openskydiver/releases")!
    private static let feed = URL(string: "https://api.github.com/repos/jakemoshel/openskydiver/releases?per_page=100")!

    public struct Release: Decodable, Sendable {
        public let tag_name: String
        public let draft: Bool

        public var page: URL { UpdateCheck.releasesPage.appendingPathComponent("tag").appendingPathComponent(tag_name) }
    }

    public static func available(for current: String) async throws -> Release? {
        var request = URLRequest(url: feed, timeoutInterval: 12)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try available(for: current, from: data)
    }

    static func available(for current: String, from data: Data) throws -> Release? {
        guard let installed = version(current) else { throw URLError(.cannotParseResponse) }
        return try JSONDecoder().decode([Release].self, from: data)
            .compactMap { release -> (Release, [Int])? in
                guard !release.draft, let candidate = version(release.tag_name),
                      installed.lexicographicallyPrecedes(candidate) else { return nil }
                return (release, candidate)
            }
            .max { $0.1.lexicographicallyPrecedes($1.1) }?.0
    }

    private static func version(_ tag: String) -> [Int]? {
        let parts = (tag.hasPrefix("v") ? tag.dropFirst() : tag[...]).split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { part in
            part.utf8.allSatisfy { (48...57).contains($0) } ? Int(part) : nil
        }
        return parts.count == 3 && numbers.count == 3 ? numbers : nil
    }
}
