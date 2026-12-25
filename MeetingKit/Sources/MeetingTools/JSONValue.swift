import Foundation

/// Any JSON, for messages whose shape is not known before they are read.
enum JSONValue: Codable, Equatable, Sendable {
    case null, bool(Bool), int(Int), double(Double), string(String)
    case array([JSONValue]), object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    subscript(_ key: String) -> JSONValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    var text: String? { if case .string(let s) = self { return s } else { return nil } }

    /// How many lists and objects lie inside each other, or nil when `bytes` cannot be JSON in UTF-8: something stays
    /// open, or closes what is not open. Counted before `init(from:)`, which goes down one call per level: a thread
    /// of a Mac has 512 KB for its calls, and a message 200 levels deep ended the program there.
    static func depth(of bytes: some Sequence<UInt8>) -> Int? {
        var open: [UInt8] = [], deepest = 0, isText = false, isEscaped = false
        for byte in bytes {
            // JSON in UTF-8 has no zero byte. In UTF-16, which the decoder would read too, brackets could hide from this.
            if byte == 0 { return nil }
            if isText {
                if isEscaped { isEscaped = false }
                else if byte == UInt8(ascii: "\\") { isEscaped = true }
                else if byte == UInt8(ascii: "\"") { isText = false }
                continue
            }
            switch byte {
            case UInt8(ascii: "\""): isText = true
            case UInt8(ascii: "["), UInt8(ascii: "{"):
                open.append(byte)
                deepest = max(deepest, open.count)
            case UInt8(ascii: "]"): if open.popLast() != UInt8(ascii: "[") { return nil }
            case UInt8(ascii: "}"): if open.popLast() != UInt8(ascii: "{") { return nil }
            default: break
            }
        }
        return open.isEmpty && !isText ? deepest : nil
    }

    static func of(_ value: some Encodable) throws -> JSONValue {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return try JSONDecoder().decode(JSONValue.self, from: e.encode(value))
    }
}

extension JSONValue: ExpressibleByStringLiteral, ExpressibleByDictionaryLiteral, ExpressibleByArrayLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByIntegerLiteral {
    init(stringLiteral value: String) { self = .string(value) }
    init(dictionaryLiteral elements: (String, JSONValue)...) { self = .object(Dictionary(elements, uniquingKeysWith: { _, b in b })) }
    init(arrayLiteral elements: JSONValue...) { self = .array(elements) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(integerLiteral value: Int) { self = .int(value) }
}
