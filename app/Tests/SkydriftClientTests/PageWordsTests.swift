import CoreGraphics
import Foundation
import Testing
@testable import SkydriftClient

@Suite struct PageWordsTests {
    private func said(_ pieces: [String], _ phrase: String, limit: Int = Int.max) -> [String] {
        PageWords(pieces.enumerated().map { ($0.offset, $0.element) }).places(of: phrase, limit: limit).map { place in
            place.map { s in String((s.text as NSString).substring(with: NSRange(location: s.range.lowerBound, length: s.range.count))) }.joined(separator: "|")
        }
    }

    @Test func wordsAreFoundAcrossLinksAndLineBreaks() {
        let page = ["We show that ", "always-on agents", " save\n  most of the cost. See ", "[4]", "."]
        #expect(said(page, "always‑on agents save most of the cost") == ["always-on agents|save\n  most of the cost."])
        #expect(said(page, "Show that Always on") == ["show that|always-on"])
    }

    @Test func everyPlaceIsFoundInOrder() {
        #expect(said(["Agents wait. ", "Then agents wait again."], "agents wait").count == 2)
    }

    @Test func ligaturesAndAccentsCount() {
        #expect(said(["An eﬃcient café"], "efficient café") == ["eﬃcient café"])
    }

    @Test func aSlipInTheMiddleOfALongPhraseIsForgiven() {
        let text = "The scheduler batches background work across sessions and cuts the total cost by half in our tests"
        #expect(said([text], "The scheduler batches background work over all sessions and cuts the total cost by half in our tests") == [text])
        #expect(said([text], "The scheduler batches something else").isEmpty)
    }

    @Test func wordsThatAreNotThereAreNotFound() {
        #expect(said(["Nothing here"], "cost").isEmpty && said(["abc"], "ab").isEmpty && said([], "cost").isEmpty)
    }

    @Test func wordsBecomeOneRectanglePerLine() {
        func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: 20) }
        #expect(TextLines.join([r(500, 10, 40), r(545, 10, 60), r(100, 32, 30), r(135, 32, 50)]) == [r(500, 10, 105), r(100, 32, 85)])
        #expect(TextLines.join([r(0, 0, 0), r(10, 10, 20)]) == [r(10, 10, 20)])  // nothing to see has no size
        #expect(TextLines.join([r(100, 10, 40), r(600, 10, 40)]).count == 2)  // the next column
        let tight = TextLines.join([r(100, 10, 40), r(100, 28, 40)])
        #expect(tight[0].maxY == tight[1].minY)
    }

    @Test func wordsOfAPiece() {
        #expect(TextLines.words(of: "one two  three", in: 4..<14).map(\.location) == [4, 9])
    }

    @Test func unicodeEdgeCasesPreserveExactSemantics() {
        // NFKC ligatures (ﬁ, ﬂ, ﬀ, ﬃ, ﬄ)
        #expect(said(["The ﬁle ﬂow is ﬀ ﬃ ﬄ done."], "file flow is ff ffi ffl done") == ["ﬁle ﬂow is ﬀ ﬃ ﬄ done."])
        // Fullwidth Latin and digits
        #expect(said(["Code: ＡＢＣｄｅｆ１２３４!"], "abcdef1234") == ["ＡＢＣｄｅｆ１２３４!"])
        // Combining marks (decomposed e + U+0301 is skipped as combining mark; base 'e' stays, matching scalar-by-scalar behavior)
        #expect(said(["re\u{0301}sume\u{0301} ready"], "resume ready") == ["re\u{0301}sume\u{0301} ready"])
        // Precomposed accents stay precomposed
        #expect(said(["Über naïve façade Zürich"], "über naïve façade zürich") == ["Über naïve façade Zürich"])
        // Surrogate pairs: emoji (non-alphabetic, 2 UTF-16 units) before target must preserve exact UTF-16 range
        #expect(said(["🚀 Launch Rocket now!"], "launch rocket") == ["Launch Rocket"])
        // Mathematical bold surrogate pairs (NFKC maps 𝐀𝐁𝐂𝐃 -> abcd)
        #expect(said(["Test 𝐀𝐁𝐂𝐃 value"], "abcd value") == ["𝐀𝐁𝐂𝐃 value"])
        // CJK, Hangul, Hiragana, Katakana, Arabic
        #expect(said(["高速な画面解析テスト"], "高速な画面解析") == ["高速な画面解析"])
        #expect(said(["한국어 테스트 문장입니다"], "한국어 테스트") == ["한국어 테스트"])
        #expect(said(["مرحبا بالعالم الجميل"], "مرحبا بالعالم") == ["مرحبا بالعالم"])
    }

    @Test func caselessBMPFastPathMatchesFoundationForEveryCodePoint() {
        let ranges: [ClosedRange<UInt32>] = [
            0x4E00...0x9FCC,
            0xAC00...0xD7A3,
            0x3041...0x3096,
            0x30A1...0x30FA,
        ]
        for range in ranges {
            for v in range {
                guard let scalar = UnicodeScalar(v) else {
                    Issue.record("Invalid scalar \(v)")
                    return
                }
                #expect(scalar.properties.isAlphabetic || scalar.properties.numericType != nil, "Non-letter scalar U+\(String(v, radix: 16))")
                let mapped = Array(String(scalar).precomposedStringWithCompatibilityMapping.lowercased().utf16)
                #expect(mapped == [UInt16(v)], "Scalar U+\(String(v, radix: 16)) mapped to \(mapped)")
            }
        }
    }

    @Test func limitCapsExactAndHeadTailMatchesInReadingOrder() {
        let pieces = ["Alpha beta.", " Alpha beta!", " Alpha beta?"]
        #expect(said(pieces, "alpha beta", limit: 0).isEmpty)
        #expect(said(pieces, "alpha beta", limit: 1) == ["Alpha beta."])
        #expect(said(pieces, "alpha beta", limit: 2) == ["Alpha beta.", "Alpha beta!"])
        #expect(said(pieces, "alpha beta", limit: 10) == ["Alpha beta.", "Alpha beta!", "Alpha beta?"])

        let longA = "The scheduler batches background work across sessions and cuts the total cost by half in our tests"
        let longB = "The scheduler batches background work across clusters and cuts the total cost by half in our tests"
        let query = "The scheduler batches background work over all nodes and cuts the total cost by half in our tests"
        #expect(said([longA, " ", longB], query, limit: 1) == [longA])
        #expect(said([longA, " ", longB], query, limit: 2) == [longA, longB])
    }

    @Test func badConditionLargeUnicodeAndHighHitPages() {
        // 10,000 Unicode pieces (~700k chars)
        let templates = [
            "OpenSkyDiver 高速な画面解析と音声制御 시스템 테스트 مرحبا بالعالم café eﬃcient ＡＢＣ１２３ 🚀 ",
            "한국어 텍스트 검색 엔진 성능 벤치마크 테스트 العربية ١٢٣٤٥ 中文网页内容测试 ",
        ]
        var unicodePieces: [(Int, String)] = []
        unicodePieces.reserveCapacity(10_000)
        for i in 0..<10_000 {
            unicodePieces.append((i, i == 9_999 ? "Target needle 高速解析 found!" : templates[i & 1]))
        }
        let pwUnicode = PageWords(unicodePieces)
        let unicodeHits = pwUnicode.places(of: "target needle 高速解析", limit: 1)
        #expect(unicodeHits.count == 1)
        #expect(unicodeHits[0].first?.piece == 9_999)

        // 190k-char page with 2,000 common-phrase hits
        let chunk = "The quick brown fox jumps over the lazy dog and always-on agents save most of the cost today. "
        let pwHits = PageWords((0..<2_000).map { ($0, chunk) })
        #expect(pwHits.places(of: "always-on agents save").count == 2_000)
        let firstFive = pwHits.places(of: "always-on agents save", limit: 5)
        #expect(firstFive.count == 5)
        #expect(firstFive.map { $0[0].piece } == [0, 1, 2, 3, 4])
    }

    @Test func textLinesWordsMatchesFoundationWhitespaceOnEdgeCasesAndLargeInput() {
        // Verify every BMP non-surrogate UInt16 matches CharacterSet.whitespacesAndNewlines
        let cs = CharacterSet.whitespacesAndNewlines
        var expectedSpaces: [UInt16] = []
        var sampleUnits: [UInt16] = []
        for v: UInt32 in 0...0xFFFF {
            guard let scalar = UnicodeScalar(v) else { continue }
            if cs.contains(scalar) {
                expectedSpaces.append(UInt16(v))
                sampleUnits.append(0x0061)  // 'a'
                sampleUnits.append(UInt16(v))
            }
        }
        sampleUnits.append(0x0062)  // 'b'
        let allSpacesText = String(utf16CodeUnits: sampleUnits, count: sampleUnits.count)
        let words = TextLines.words(of: allSpacesText, in: 0..<sampleUnits.count)
        #expect(words.count == expectedSpaces.count + 1)
        #expect(words.allSatisfy { $0.length == 1 })

        // 20k-char bad condition with mixed ASCII/Unicode whitespace and surrogate pairs
        let unit = "alpha\tbeta\ngamma\r\ndelta\u{00A0}epsilon\u{3000}🚀zeta  "
        let big = String(repeating: unit, count: 550)
        let ns = big as NSString
        let got = TextLines.words(of: big, in: 0..<ns.length)
        #expect(got.count == 550 * 6)
        #expect(TextLines.words(of: big, in: 10..<10).isEmpty)
        #expect(TextLines.words(of: "   \n\t\u{00A0}  ", in: 0..<8).isEmpty)
    }
}
