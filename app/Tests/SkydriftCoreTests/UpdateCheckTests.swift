import Foundation
import Testing
@testable import SkydriftCore

@Test func updateCheckIncludesPublishedPreviewsAndOrdersVersionsNumerically() throws {
    let feed = Data("""
    [
      {"tag_name":"v0.9.0","draft":false,"prerelease":true},
      {"tag_name":"v0.10.0","draft":false,"prerelease":true},
      {"tag_name":"v2.0.0","draft":true,"prerelease":false},
      {"tag_name":"continuous","draft":false,"prerelease":false}
    ]
    """.utf8)
    let update = try UpdateCheck.available(for: "0.2.1", from: feed)
    #expect(update?.tag_name == "v0.10.0")
    #expect(update?.page.absoluteString == "https://github.com/jakemoshel/openskydiver/releases/tag/v0.10.0")
    #expect(try UpdateCheck.available(for: "0.10.0", from: feed) == nil)
}
