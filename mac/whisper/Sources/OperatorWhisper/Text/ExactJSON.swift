import Foundation

/// JSON with every string as its exact code points and every object as its members in order.
///
/// `JSONSerialization` cannot give a tokenizer's vocabulary exactly. It drops a U+FEFF at the
/// start of a string, so "\u{FEFF}#" and "#" become one key and one of the two pieces is lost
/// (Gemma 4 has three such pairs). And `[String: Int]` compares keys by canonical equivalence:
/// ";" and the Greek question mark U+037E are one key (Gemma 4 has 434 such pairs).
indirect enum ExactJSON {
    case object([(key: Scalars, value: ExactJSON)])
    case array([ExactJSON])
    case string(Scalars)
    case integer(Int)
    /// A fraction, true, false or null: no tokenizer field read here has one.
    case other

    /// The first member with this key.
    subscript(key: String) -> ExactJSON? {
        guard case .object(let members) = self else { return nil }
        let key = key.scalars
        return members.first { $0.key == key }?.value
    }
    var members: [(key: Scalars, value: ExactJSON)]? { if case .object(let members) = self { members } else { nil } }
    var elements: [ExactJSON]? { if case .array(let elements) = self { elements } else { nil } }
    var scalars: Scalars? { if case .string(let scalars) = self { scalars } else { nil } }
    var integer: Int? { if case .integer(let value) = self { value } else { nil } }

    init(_ data: Data) throws {
        self = try data.withUnsafeBytes { raw in
            var parser = Parser(bytes: raw.bindMemory(to: UInt8.self))
            // A byte order mark before the document is not part of it.
            if raw.starts(with: [0xEF, 0xBB, 0xBF]) { parser.at = 3 }
            let value = try parser.value(depth: 0)
            parser.skipSpace()
            guard parser.at == parser.bytes.count else { throw parser.error("text after the document") }
            return value
        }
    }

    private struct Parser {
        let bytes: UnsafeBufferPointer<UInt8>
        var at = 0

        func error(_ what: String) -> TokenizerError { TokenizerError(description: "Invalid JSON at byte \(at): \(what)") }

        mutating func skipSpace() {
            while at < bytes.count, [0x20, 0x0A, 0x0D, 0x09].contains(bytes[at]) { at += 1 }
        }

        mutating func expect(_ byte: UInt8) throws {
            guard at < bytes.count, bytes[at] == byte else { throw error("expected \"\(Character(UnicodeScalar(byte)))\"") }
            at += 1
        }

        mutating func value(depth: Int) throws -> ExactJSON {
            guard depth < 256 else { throw error("nested too deeply") }
            skipSpace()
            guard at < bytes.count else { throw error("unexpected end") }
            switch bytes[at] {
            case UInt8(ascii: "{"):
                at += 1
                var members: [(key: Scalars, value: ExactJSON)] = []
                skipSpace()
                if at < bytes.count, bytes[at] == UInt8(ascii: "}") { at += 1; return .object(members) }
                while true {
                    skipSpace()
                    let key = try string()
                    skipSpace()
                    try expect(UInt8(ascii: ":"))
                    members.append((key, try value(depth: depth + 1)))
                    skipSpace()
                    if at < bytes.count, bytes[at] == UInt8(ascii: ",") { at += 1; continue }
                    try expect(UInt8(ascii: "}"))
                    return .object(members)
                }
            case UInt8(ascii: "["):
                at += 1
                var elements: [ExactJSON] = []
                skipSpace()
                if at < bytes.count, bytes[at] == UInt8(ascii: "]") { at += 1; return .array(elements) }
                while true {
                    elements.append(try value(depth: depth + 1))
                    skipSpace()
                    if at < bytes.count, bytes[at] == UInt8(ascii: ",") { at += 1; continue }
                    try expect(UInt8(ascii: "]"))
                    return .array(elements)
                }
            case UInt8(ascii: "\""):
                return .string(try string())
            default:
                let start = at
                while at < bytes.count, !Array(",]} \n\r\t".utf8).contains(bytes[at]) { at += 1 }
                let text = String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<at]), as: UTF8.self)
                if ["true", "false", "null"].contains(text) { return .other }
                guard let whole = Parser.number(bytes[start..<at]) else { throw error("unexpected \(text.prefix(20))") }
                // An integer too large for Int is `other`: a reader that needs an integer rejects it.
                return whole ? Int(text).map { .integer($0) } ?? .other : .other
            }
        }

        /// RFC 8259's number: -? (0 | [1-9][0-9]*) (.[0-9]+)? ([eE][+-]?[0-9]+)?. True for one
        /// without fraction and exponent, nil for anything else ("+1", "01", "1.", "NaN").
        private static func number(_ text: Slice<UnsafeBufferPointer<UInt8>>) -> Bool? {
            var at = text.startIndex
            func digits() -> Int {
                let start = at
                while at < text.endIndex, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(text[at]) { at += 1 }
                return at - start
            }
            if at < text.endIndex, text[at] == UInt8(ascii: "-") { at += 1 }
            let first = at
            let count = digits()
            guard count == 1 || (count > 1 && text[first] != UInt8(ascii: "0")) else { return nil }
            var whole = true
            if at < text.endIndex, text[at] == UInt8(ascii: ".") {
                at += 1
                whole = false
                guard digits() > 0 else { return nil }
            }
            if at < text.endIndex, text[at] == UInt8(ascii: "e") || text[at] == UInt8(ascii: "E") {
                at += 1
                whole = false
                if at < text.endIndex, text[at] == UInt8(ascii: "+") || text[at] == UInt8(ascii: "-") { at += 1 }
                guard digits() > 0 else { return nil }
            }
            return at == text.endIndex ? whole : nil
        }

        /// A string's code points. Invalid UTF-8 and lone surrogates become U+FFFD.
        mutating func string() throws -> Scalars {
            try expect(UInt8(ascii: "\""))
            var scalars: Scalars = []
            while true {
                let start = at
                while at < bytes.count, bytes[at] != UInt8(ascii: "\""), bytes[at] != UInt8(ascii: "\\"), bytes[at] >= 0x20 { at += 1 }
                guard at < bytes.count else { throw error("unterminated string") }
                guard bytes[at] >= 0x20 else { throw error("control character in a string") }
                if at > start {
                    scalars += String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<at]), as: UTF8.self).unicodeScalars
                }
                at += 1
                if bytes[at - 1] == UInt8(ascii: "\"") { return scalars }
                guard at < bytes.count else { throw error("unterminated escape") }
                at += 1
                switch bytes[at - 1] {
                case UInt8(ascii: "\""): scalars.append("\"")
                case UInt8(ascii: "\\"): scalars.append("\\")
                case UInt8(ascii: "/"): scalars.append("/")
                case UInt8(ascii: "b"): scalars.append("\u{08}")
                case UInt8(ascii: "f"): scalars.append("\u{0C}")
                case UInt8(ascii: "n"): scalars.append("\n")
                case UInt8(ascii: "r"): scalars.append("\r")
                case UInt8(ascii: "t"): scalars.append("\t")
                case UInt8(ascii: "u"):
                    var unit = try hex4()
                    if (0xD800..<0xDC00).contains(unit), at + 1 < bytes.count, bytes[at] == UInt8(ascii: "\\"), bytes[at + 1] == UInt8(ascii: "u") {
                        let mark = at
                        at += 2
                        let low = try hex4()
                        if (0xDC00..<0xE000).contains(low) {
                            unit = 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00)
                        } else {
                            at = mark
                        }
                    }
                    scalars.append(Unicode.Scalar(unit) ?? "\u{FFFD}")
                default: throw error("unknown escape")
                }
            }
        }

        /// Exactly four hexadecimal digits (`UInt32(_:radix:)` alone would accept "+041").
        private mutating func hex4() throws -> UInt32 {
            guard at + 4 <= bytes.count else { throw error("invalid \\u escape") }
            var unit: UInt32 = 0
            for byte in bytes[at..<(at + 4)] {
                guard let digit = Character(UnicodeScalar(byte)).hexDigitValue else { throw error("invalid \\u escape") }
                unit = unit << 4 | UInt32(digit)
            }
            at += 4
            return unit
        }
    }
}
