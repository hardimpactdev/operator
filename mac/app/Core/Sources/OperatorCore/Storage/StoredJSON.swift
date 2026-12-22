import Foundation

/// Any JSON value, as Operator stores it. Fields the native app does not know (older runs' `audioPath`,
/// a newer build's settings) go through it so they survive a read and a write.
public enum StoredJSON: Sendable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([StoredJSON])
    case object([String: StoredJSON])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int64.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .double(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([StoredJSON].self) { self = .array(value) }
        else { self = .object(try container.decode([String: StoredJSON].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// `JSON.parse`: nil when the text is not JSON.
    public static func parse(_ text: String) -> StoredJSON? {
        try? JSONDecoder().decode(StoredJSON.self, from: Data(text.utf8))
    }

    /// Compact JSON with sorted keys.
    public var text: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(self), as: UTF8.self)) ?? "null"
    }

    public var string: String? { if case .string(let value) = self { value } else { nil } }
    public var bool: Bool? { if case .bool(let value) = self { value } else { nil } }
    public var array: [StoredJSON]? { if case .array(let value) = self { value } else { nil } }
    public var object: [String: StoredJSON]? { if case .object(let value) = self { value } else { nil } }
    /// Any JSON number.
    public var number: Double? {
        switch self {
        case .int(let value): Double(value)
        case .double(let value): value
        default: nil
        }
    }
    public var isNull: Bool { self == .null }

    public subscript(key: String) -> StoredJSON? { object?[key] }
}

extension Decoder {
    /// The value as a JSON object; anything else reads as an empty object (all defaults).
    func storedObject() throws -> [String: StoredJSON] {
        try StoredJSON(from: self).object ?? [:]
    }
}

/// JavaScript's whitespace (`\s`, `String.prototype.trim`), which the stored data was cleaned with.
let jsWhitespace: Set<Unicode.Scalar> = {
    var set: Set<Unicode.Scalar> = ["\t", "\n", "\u{0B}", "\u{0C}", "\r", " ", "\u{A0}", "\u{1680}", "\u{2028}",
                                    "\u{2029}", "\u{202F}", "\u{205F}", "\u{3000}", "\u{FEFF}"]
    for value in 0x2000...0x200A { set.insert(Unicode.Scalar(UInt32(value))!) }
    return set
}()

extension String {
    /// `String.prototype.trim()`.
    var jsTrimmed: String {
        let scalars = unicodeScalars
        guard let start = scalars.firstIndex(where: { !jsWhitespace.contains($0) }) else { return "" }
        let end = scalars.lastIndex(where: { !jsWhitespace.contains($0) })!
        return String(scalars[start...end])
    }

    /// `text.trim().length > 0`.
    var isJSBlank: Bool { unicodeScalars.allSatisfy { jsWhitespace.contains($0) } }

    /// `text.trim().split(/\s+/)` without empty parts.
    var jsWords: [String] {
        var words: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in unicodeScalars {
            if jsWhitespace.contains(scalar) {
                if !current.isEmpty { words.append(String(current)); current = .init() }
            } else {
                current.append(scalar)
            }
        }
        if !current.isEmpty { words.append(String(current)) }
        return words
    }
}

extension Array where Element: Hashable {
    /// `[...new Set(array)]`: first occurrences, in order.
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
