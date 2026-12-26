import CoreGraphics
import Foundation

/// Non-generic core for `PageWords<Piece>` so the hot indexing and search loops
/// compile as fully specialized machine code regardless of `Piece`.
private enum PageWordsCore {
    struct Source {
        var piece: Int32
        var from: Int32
        var to: Int32
    }

    enum NormalizedScalar {
        case skip
        case one(UInt16)
        case many([UInt16])
    }

    /// BMP ranges whose assigned scalars are guaranteed alphabetic, NFKC-invariant,
    /// and caseless (Hiragana, Katakana, CJK Unified Ideographs, Hangul Syllables).
    @inline(__always)
    static func isCaselessBMPIdentity(_ v: UInt32) -> Bool {
        (v >= 0x4E00 && v <= 0x9FCC)
            || (v >= 0xAC00 && v <= 0xD7A3)
            || (v >= 0x3041 && v <= 0x3096)
            || (v >= 0x30A1 && v <= 0x30FA)
    }

    @inline(__always)
    static func normalizeScalar(_ scalar: UnicodeScalar, cache: inout [UInt32: NormalizedScalar]) -> NormalizedScalar {
        let v = scalar.value
        if let cached = cache[v] { return cached }
        let norm: NormalizedScalar
        if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
            // "ﬁ" counts as "fi", an accented letter as itself.
            let mapped = String(scalar).precomposedStringWithCompatibilityMapping.lowercased()
            let u16 = mapped.utf16
            if u16.count == 1, let only = u16.first {
                norm = .one(only)
            } else if u16.isEmpty {
                norm = .skip
            } else {
                norm = .many(Array(u16))
            }
        } else {
            norm = .skip
        }
        cache[v] = norm
        return norm
    }

    /// Appends normalized letters and their source spans. Returns `true` if `text` is pure ASCII.
    static func appendLetters(
        of text: String,
        pieceIdx: Int32,
        units: inout [UInt16],
        source: inout [Source],
        cache: inout [UInt32: NormalizedScalar]
    ) -> Bool {
        let nonASCIIStart: Int? = text.utf8.withContiguousStorageIfAvailable { buf -> Int? in
            let count = buf.count
            var i = 0
            while i < count {
                let b = buf[i]
                if b >= 0x80 { return i }
                let next = i &+ 1
                if (b >= 97 && b <= 122) || (b >= 48 && b <= 57) {
                    units.append(UInt16(b))
                    source.append(Source(piece: pieceIdx, from: Int32(i), to: Int32(next)))
                } else if b >= 65 && b <= 90 {
                    units.append(UInt16(b &+ 32))
                    source.append(Source(piece: pieceIdx, from: Int32(i), to: Int32(next)))
                }
                i = next
            }
            return nil
        } ?? 0

        guard let startByte = nonASCIIStart else { return true }

        var at = startByte
        let startIndex = text.utf8.index(text.utf8.startIndex, offsetBy: startByte)
        for scalar in text[startIndex...].unicodeScalars {
            let next = at &+ scalar.utf16.count
            let v = scalar.value
            if v < 0x80 {
                if (v >= 97 && v <= 122) || (v >= 48 && v <= 57) {
                    units.append(UInt16(v))
                    source.append(Source(piece: pieceIdx, from: Int32(at), to: Int32(next)))
                } else if v >= 65 && v <= 90 {
                    units.append(UInt16(v &+ 32))
                    source.append(Source(piece: pieceIdx, from: Int32(at), to: Int32(next)))
                }
            } else if isCaselessBMPIdentity(v) {
                units.append(UInt16(v))
                source.append(Source(piece: pieceIdx, from: Int32(at), to: Int32(next)))
            } else {
                switch normalizeScalar(scalar, cache: &cache) {
                case .skip:
                    break
                case .one(let u):
                    units.append(u)
                    source.append(Source(piece: pieceIdx, from: Int32(at), to: Int32(next)))
                case .many(let us):
                    let src = Source(piece: pieceIdx, from: Int32(at), to: Int32(next))
                    for u in us {
                        units.append(u)
                        source.append(src)
                    }
                }
            }
            at = next
        }
        return false
    }

    static func phraseUnits(of text: String) -> [UInt16] {
        var units: [UInt16] = []
        units.reserveCapacity(text.utf8.count)
        let nonASCIIStart: Int? = text.utf8.withContiguousStorageIfAvailable { buf -> Int? in
            let count = buf.count
            var i = 0
            while i < count {
                let b = buf[i]
                if b >= 0x80 { return i }
                if (b >= 97 && b <= 122) || (b >= 48 && b <= 57) {
                    units.append(UInt16(b))
                } else if b >= 65 && b <= 90 {
                    units.append(UInt16(b &+ 32))
                }
                i &+= 1
            }
            return nil
        } ?? 0

        guard let startByte = nonASCIIStart else { return units }

        var cache: [UInt32: NormalizedScalar] = [:]
        let startIndex = text.utf8.index(text.utf8.startIndex, offsetBy: startByte)
        for scalar in text[startIndex...].unicodeScalars {
            let v = scalar.value
            if v < 0x80 {
                if (v >= 97 && v <= 122) || (v >= 48 && v <= 57) {
                    units.append(UInt16(v))
                } else if v >= 65 && v <= 90 {
                    units.append(UInt16(v &+ 32))
                }
            } else if isCaselessBMPIdentity(v) {
                units.append(UInt16(v))
            } else {
                switch normalizeScalar(scalar, cache: &cache) {
                case .skip:
                    break
                case .one(let u):
                    units.append(u)
                case .many(let us):
                    units.append(contentsOf: us)
                }
            }
        }
        return units
    }

    static func allMatches(of needle: [UInt16], in letters: [UInt16], limit: Int) -> [Range<Int>] {
        var out: [Range<Int>] = []
        let n = needle.count
        letters.withUnsafeBufferPointer { hay in
            needle.withUnsafeBufferPointer { ned in
                var from = 0
                while out.count < limit,
                      let loc = firstMatch(of: ned, in: hay, from: from, end: hay.count)
                {
                    out.append(loc..<(loc + n))
                    from = loc + n
                }
            }
        }
        return out
    }

    static func headTailMatches(
        units: [UInt16],
        endLen: Int,
        in letters: [UInt16],
        limit: Int
    ) -> [Range<Int>] {
        let head = Array(units.prefix(endLen))
        let tail = Array(units.suffix(endLen))
        let maxWindow = units.count * 13 / 10
        var out: [Range<Int>] = []
        letters.withUnsafeBufferPointer { hay in
            head.withUnsafeBufferPointer { headBuf in
                tail.withUnsafeBufferPointer { tailBuf in
                    var searchFrom = 0
                    while out.count < limit,
                          let hLoc = firstMatch(of: headBuf, in: hay, from: searchFrom, end: hay.count)
                    {
                        let afterHead = hLoc + endLen
                        let tailEnd = min(hay.count, afterHead + maxWindow)
                        if let tLoc = firstMatch(of: tailBuf, in: hay, from: afterHead, end: tailEnd) {
                            out.append(hLoc..<(tLoc + endLen))
                        }
                        searchFrom = afterHead
                    }
                }
            }
        }
        return out
    }

    @inline(__always)
    static func firstMatch(
        of needle: UnsafeBufferPointer<UInt16>,
        in haystack: UnsafeBufferPointer<UInt16>,
        from start: Int,
        end: Int
    ) -> Int? {
        let n = needle.count
        guard n > 0, start + n <= end else { return nil }
        let limit = end - n
        let first = needle[0]
        let lastOffset = n - 1
        let last = needle[lastOffset]
        var i = start
        while i <= limit {
            if haystack[i] == first && haystack[i &+ lastOffset] == last {
                var j = 1
                while j < lastOffset && haystack[i &+ j] == needle[j] {
                    j &+= 1
                }
                if j == lastOffset { return i }
            }
            i &+= 1
        }
        return nil
    }

    @inline(__always)
    static func isClosingPunctuation(_ u: UInt16) -> Bool {
        switch u {
        case 0x002E, 0x002C, 0x003B, 0x003A, 0x0021, 0x003F,
             0x0029, 0x005D, 0x0025, 0x201D, 0x0022:
            return true
        default:
            return false
        }
    }

    static func extendClosingPunctuation(in text: String, isASCII: Bool, end initialEnd: Int) -> Int {
        var end = initialEnd
        if isASCII {
            let extended: Int? = text.utf8.withContiguousStorageIfAvailable { buf in
                var e = end
                while e < buf.count, isClosingPunctuation(UInt16(buf[e])) { e &+= 1 }
                return e
            }
            if let extended { return extended }
        }
        let ns = text as NSString
        while end < ns.length, isClosingPunctuation(ns.character(at: end)) { end &+= 1 }
        return end
    }
}

/// The readable text of a page as a row of pieces, searchable by what it says.
/// Only letters and digits count: a model copies words well, and spaces, quotes,
/// dashes and line breaks badly.
struct PageWords<Piece> {
    struct Span {
        var piece: Piece
        /// UTF-16 places in the piece's text.
        var range: Range<Int>
        var text: String
    }

    static var shortest: Int { 4 }
    /// A phrase with a slip in its middle is still found by its two ends.
    private static var end: Int { 18 }

    private let pieces: [(piece: Piece, text: String)]
    private let pieceIsASCII: [Bool]
    private let letters: [UInt16]
    /// For each UTF-16 unit of `letters`: its piece, and where it came from.
    private let source: [PageWordsCore.Source]

    init(_ pieces: [(piece: Piece, text: String)]) {
        let estimated = pieces.reduce(0) { $0 + $1.text.utf8.count }
        var units: [UInt16] = []
        var source: [PageWordsCore.Source] = []
        var asciiFlags: [Bool] = []
        units.reserveCapacity(estimated)
        source.reserveCapacity(estimated)
        asciiFlags.reserveCapacity(pieces.count)
        var cache: [UInt32: PageWordsCore.NormalizedScalar] = [:]

        for (i, p) in pieces.enumerated() {
            let isASCII = PageWordsCore.appendLetters(
                of: p.text,
                pieceIdx: Int32(i),
                units: &units,
                source: &source,
                cache: &cache
            )
            asciiFlags.append(isASCII)
        }
        self.pieces = pieces
        self.pieceIsASCII = asciiFlags
        self.letters = units
        self.source = source
    }

    /// Every place that says `phrase`, in reading order.
    func places(of phrase: String, limit: Int = Int.max) -> [[Span]] {
        guard limit > 0 else { return [] }
        let units = PageWordsCore.phraseUnits(of: phrase)
        guard units.count >= Self.shortest else { return [] }

        let exact = PageWordsCore.allMatches(of: units, in: letters, limit: limit)
        if !exact.isEmpty { return exact.map(spans) }

        guard units.count >= Self.end * 2 + 8 else { return [] }
        return PageWordsCore.headTailMatches(units: units, endLen: Self.end, in: letters, limit: limit).map(spans)
    }

    private func spans(_ r: Range<Int>) -> [Span] {
        var out: [Span] = []
        var curPiece = -1
        var curFrom = 0
        var curTo = 0
        for s in source[r] {
            let p = Int(s.piece)
            if p == curPiece {
                curTo = Int(s.to)
            } else {
                if curPiece >= 0 {
                    let text = pieces[curPiece].text
                    let end = PageWordsCore.extendClosingPunctuation(in: text, isASCII: pieceIsASCII[curPiece], end: curTo)
                    out.append(Span(piece: pieces[curPiece].piece, range: curFrom..<end, text: text))
                }
                curPiece = p
                curFrom = Int(s.from)
                curTo = Int(s.to)
            }
        }
        if curPiece >= 0 {
            let text = pieces[curPiece].text
            let end = PageWordsCore.extendClosingPunctuation(in: text, isASCII: pieceIsASCII[curPiece], end: curTo)
            out.append(Span(piece: pieces[curPiece].piece, range: curFrom..<end, text: text))
        }
        return out
    }
}

/// One rectangle per line of text, from the rectangles of its words.
enum TextLines {
    /// Precomputed BMP bitmap matching `CharacterSet.whitespacesAndNewlines` for every `UInt16`.
    private static let whitespaceBitmap: [UInt64] = {
        var bits = [UInt64](repeating: 0, count: 1024)
        let cs = CharacterSet.whitespacesAndNewlines
        for v: UInt32 in 0...0xFFFF {
            if let scalar = UnicodeScalar(v), cs.contains(scalar) {
                bits[Int(v >> 6)] |= (1 as UInt64) << (v & 63)
            }
        }
        return bits
    }()

    @inline(__always)
    private static func isWhitespace(_ u: UInt16) -> Bool {
        if u < 0x80 {
            return u == 0x20 || (u >= 0x09 && u <= 0x0D)
        }
        return (whitespaceBitmap[Int(u >> 6)] & ((1 as UInt64) << (u & 63))) != 0
    }

    /// UTF-16 ranges of the words of `text` inside `range`.
    static func words(of text: String, in range: Range<Int>) -> [NSRange] {
        let s = text as NSString
        let lower = range.lowerBound
        let end = min(range.upperBound, s.length)
        guard end > lower else { return [] }
        let count = end - lower
        var buf = [UInt16](repeating: 0, count: count)
        s.getCharacters(&buf, range: NSRange(location: lower, length: count))

        var out: [NSRange] = []
        var start: Int?
        for offset in 0..<count {
            let space = isWhitespace(buf[offset])
            if space {
                if let from = start {
                    out.append(NSRange(location: from, length: (lower &+ offset) - from))
                    start = nil
                }
            } else if start == nil {
                start = lower &+ offset
            }
        }
        if let from = start {
            out.append(NSRange(location: from, length: end - from))
        }
        return out
    }

    static func join(_ words: [CGRect]) -> [CGRect] {
        var lines: [CGRect] = []
        for w in words where w.width > 0.5 && w.height > 0.5 {
            if let last = lines.last {
                let shared = min(last.maxY, w.maxY) - max(last.minY, w.minY)
                let gap = w.minX - last.maxX
                // The same line unless the text jumped back or to another column.
                if shared >= min(last.height, w.height) / 2, gap > -w.height, gap < max(last.height, w.height) * 3 {
                    lines[lines.count - 1] = last.union(w)
                    continue
                }
            }
            lines.append(w)
        }
        // Line boxes of tight text overlap by a point or two, which would show as a darker strip.
        for i in lines.indices.dropFirst() {
            let over = lines[i - 1].maxY - lines[i].minY
            if over > 0, over < lines[i].height / 2, lines[i].minY > lines[i - 1].minY { lines[i - 1].size.height -= over }
        }
        return lines
    }
}
