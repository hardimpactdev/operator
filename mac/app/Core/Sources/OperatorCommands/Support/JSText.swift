import Foundation
import OperatorCore

/// The JavaScript string and regular-expression behaviour `src/routines/` relies on, so the port
/// reads the same phrases the same way.

/// JavaScript's whitespace (`\s`, `String.prototype.trim`).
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

    /// `length` in JavaScript: UTF-16 code units.
    var jsLength: Int { utf16.count }

    /// Case and diacritics folded (`normalize("NFD").replace(/\p{M}/gu, "")`, lowercased).
    var foldedLowercase: String {
        var scalars = String.UnicodeScalarView()
        for scalar in decomposedStringWithCanonicalMapping.unicodeScalars where scalar.properties.generalCategory.isMark == false {
            scalars.append(scalar)
        }
        return String(scalars).lowercased()
    }

    /// Only letters and digits (`replace(/[^\p{L}\p{N}]/gu, "")`).
    var lettersAndDigits: String {
        String(String.UnicodeScalarView(unicodeScalars.filter { $0.isLetterOrDigit }))
    }

    /// `slice(from)` and `slice(0, to)` on the string's characters' UTF-16 offsets.
    func utf16Slice(_ start: Int, _ end: Int? = nil) -> String {
        let units = Array(utf16)
        let lower = Swift.max(0, Swift.min(start, units.count))
        let upper = Swift.max(lower, Swift.min(end ?? units.count, units.count))
        return String(decoding: units[lower..<upper], as: UTF16.self)
    }
}

extension Unicode.Scalar {
    /// `\p{L}` or `\p{N}`.
    var isLetterOrDigit: Bool {
        switch properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber: true
        default: false
        }
    }
}

extension Unicode.GeneralCategory {
    var isMark: Bool { self == .nonspacingMark || self == .spacingMark || self == .enclosingMark }
}

/// A regular expression with JavaScript's `exec`, `test`, `matchAll` and `replace`.
/// NSRegularExpression (ICU) reads the patterns `src/routines/` uses the same way.
struct JSRegex: @unchecked Sendable {
    let expression: NSRegularExpression

    init(_ pattern: String, ignoreCase: Bool = false) {
        // The patterns are constants of this module: a bad one is a programming error.
        expression = try! NSRegularExpression(pattern: pattern, options: ignoreCase ? [.caseInsensitive] : [])
    }

    /// One match: `groups[0]` is the whole match; a group that did not take part is nil.
    struct Match {
        var groups: [String?]
        /// UTF-16 offsets, as JavaScript's `index`.
        var index: Int
        var length: Int
        subscript(_ group: Int) -> String? { group < groups.count ? groups[group] : nil }
    }

    func exec(_ text: String) -> Match? {
        let range = NSRange(text.startIndex..., in: text)
        return expression.firstMatch(in: text, range: range).map { Self.match($0, in: text) }
    }

    func test(_ text: String) -> Bool { exec(text) != nil }

    func matchAll(_ text: String) -> [Match] {
        expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { Self.match($0, in: text) }
    }

    /// `replace` with a template (`$1`); with `global` every match, else the first.
    func replace(_ text: String, with template: String, global: Bool = true) -> String {
        let whole = NSRange(text.startIndex..., in: text)
        if global { return expression.stringByReplacingMatches(in: text, range: whole, withTemplate: template) }
        guard let first = expression.firstMatch(in: text, range: whole) else { return text }
        let replacement = expression.replacementString(for: first, in: text, offset: 0, template: template)
        return (text as NSString).replacingCharacters(in: first.range, with: replacement)
    }

    private static func match(_ result: NSTextCheckingResult, in text: String) -> Match {
        let groups = (0..<result.numberOfRanges).map { index -> String? in
            let range = result.range(at: index)
            guard range.location != NSNotFound, let swiftRange = Range(range, in: text) else { return nil }
            return String(text[swiftRange])
        }
        return Match(groups: groups, index: result.range.location, length: result.range.length)
    }
}

extension Array where Element: Hashable {
    /// `[...new Set(array)]`: first occurrences, in order.
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

/// A new ID (`crypto.randomUUID()`).
public func newCommandID() -> String { UUID().uuidString.lowercased() }

/// `new Date().toISOString()`.
func isoString(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    formatter.timeZone = TimeZone(identifier: "UTC")
    return formatter.string(from: date)
}

/// Milliseconds between two dates, rounded (`Math.round(performance.now() - start)`).
func milliseconds(from start: Date, to end: Date) -> Int { Int((end.timeIntervalSince(start) * 1000).rounded()) }

extension StoredJSON {
    /// A helper event's JSON as stored JSON (whole numbers stay whole).
    init(_ helper: HelperJSON) {
        switch helper {
        case .null: self = .null
        case .bool(let value): self = .bool(value)
        case .number(let value): self = value.rounded() == value && abs(value) < 9e15 ? .int(Int64(value)) : .double(value)
        case .string(let value): self = .string(value)
        case .array(let value): self = .array(value.map(StoredJSON.init))
        case .object(let value): self = .object(value.mapValues(StoredJSON.init))
        }
    }

    /// The value with keys sorted, as one line of JSON (`JSON.stringify` for comparisons and sizes).
    var compact: String { text }
}
