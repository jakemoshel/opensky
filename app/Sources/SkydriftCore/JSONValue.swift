import Foundation

/// A small dynamic JSON value, used for event payloads whose shape the brain
/// may extend. Typed accessors keep call sites short.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let n = try? c.decode(Double.self) { self = .number(n); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let a = try? c.decode([JSONValue].self) { self = .array(a); return }
        if let o = try? c.decode([String: JSONValue].self) { self = .object(o); return }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "not JSON")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n):
            if n.rounded() == n, abs(n) < 1e15 { try c.encode(Int64(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var string: String? { if case .string(let s) = self { return s }; return nil }
    public var double: Double? {
        switch self {
        case .number(let n): return n
        case .string(let s): return Double(s)
        default: return nil
        }
    }
    public var int: Int? { double.map { Int($0.rounded()) } }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    public var object: [String: JSONValue]? { if case .object(let o) = self { return o }; return nil }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
    ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral
{
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, b in b }))
    }
    public init(nilLiteral: ()) { self = .null }
}

enum ProtocolJSON {
    private static let envelopeEncoderKey = "dev.skydrift.protocol.envelopeEncoder"
    private static let plainEncoderKey = "dev.skydrift.protocol.plainEncoder"
    private static let decoderKey = "dev.skydrift.protocol.decoder"

    static var envelopeEncoder: JSONEncoder {
        if let enc = Thread.current.threadDictionary[envelopeEncoderKey] as? JSONEncoder { return enc }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        Thread.current.threadDictionary[envelopeEncoderKey] = enc
        return enc
    }

    static var plainEncoder: JSONEncoder {
        if let enc = Thread.current.threadDictionary[plainEncoderKey] as? JSONEncoder { return enc }
        let enc = JSONEncoder()
        Thread.current.threadDictionary[plainEncoderKey] = enc
        return enc
    }

    static var decoder: JSONDecoder {
        if let dec = Thread.current.threadDictionary[decoderKey] as? JSONDecoder { return dec }
        let dec = JSONDecoder()
        Thread.current.threadDictionary[decoderKey] = dec
        return dec
    }

    static func encodeEnvelope<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try envelopeEncoder.encode(value), as: UTF8.self)
    }
}

extension JSONValue {
    /// Convert a Foundation `JSONSerialization` object into a `JSONValue` without throwing `DecodingError`s.
    static func from(jsonObject obj: Any) throws -> JSONValue {
        if obj is NSNull { return .null }
        if let s = obj as? String { return .string(s) }
        if let n = obj as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            return .number(n.doubleValue)
        }
        if let a = obj as? [Any] {
            return .array(try a.map(from(jsonObject:)))
        }
        if let d = obj as? [String: Any] {
            var out = [String: JSONValue](minimumCapacity: d.count)
            for (k, v) in d { out[k] = try from(jsonObject: v) }
            return .object(out)
        }
        throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "not JSON"))
    }

    /// Decode UTF-8 JSON bytes into a `JSONValue` via `JSONSerialization` (zero `DecodingError` storm).
    public static func from(jsonData data: Data) throws -> JSONValue {
        let obj = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        return try from(jsonObject: obj)
    }

    /// Encode any Encodable into a JSONValue (round trip through JSON).
    public static func from<T: Encodable>(_ value: T) throws -> JSONValue {
        if let existing = value as? JSONValue { return existing }
        let data = try ProtocolJSON.plainEncoder.encode(value)
        return try from(jsonData: data)
    }

    /// Decode a JSONValue into a Decodable type.
    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        if type == JSONValue.self, let v = self as? T { return v }
        let data = try ProtocolJSON.plainEncoder.encode(self)
        return try ProtocolJSON.decoder.decode(type, from: data)
    }
}
