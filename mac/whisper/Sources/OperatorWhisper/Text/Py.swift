import Foundation

/// A string as Python sees it: a sequence of code points. Python indexes, slices, measures
/// and compares strings by code point. Swift's `String` compares by canonical equivalence
/// ("é" == "e\u{301}") and counts grapheme clusters, so the ported worker code keeps text as
/// scalar arrays wherever Python's result depends on indexes, lengths or equality.
typealias Scalars = [Unicode.Scalar]

extension String {
    var scalars: Scalars { Array(unicodeScalars) }
    init(_ scalars: Scalars) {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars)
        self.init(view)
    }
}

/// Python 3 `str` semantics used by the worker. Python's `re` defines `\w`, `\s`, `\d` and
/// `\b` through these predicates; ICU (NSRegularExpression) does not (its `\w` includes
/// combining marks and connector punctuation, Python's includes numbers such as "²" and
/// "½"). So the worker's regular expressions are ported as explicit scans over these
/// predicates. `whisper-checks` compares every predicate and case mapping with Python for
/// all assigned code points.
enum Py {
    /// `str.isspace()`: category Zs or bidirectional class WS, B or S. Also `re`'s `\s`.
    static func isSpace(_ c: Unicode.Scalar) -> Bool {
        switch c.value {
        case 0x09...0x0D, 0x1C...0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
            return true
        default:
            return false
        }
    }

    /// `str.isalpha()`: categories Lu, Ll, Lt, Lm, Lo.
    static func isAlpha(_ c: Unicode.Scalar) -> Bool {
        switch c.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }

    /// `str.isdecimal()`, also `re`'s `\d`: category Nd.
    static func isDecimal(_ c: Unicode.Scalar) -> Bool { c.properties.generalCategory == .decimalNumber }

    /// `str.isdigit()`: numeric type decimal or digit ("²" is a digit, "½" is not).
    static func isDigit(_ c: Unicode.Scalar) -> Bool {
        let type = c.properties.numericType
        return type == .decimal || type == .digit
    }

    /// `re`'s `\w`: `str.isalnum()` (alpha or any numeric type) or "_".
    static func isWord(_ c: Unicode.Scalar) -> Bool {
        isAlpha(c) || c.properties.numericType != nil || c == "_"
    }

    /// `str.isupper()` for one character: the Uppercase property.
    static func isUpper(_ c: Unicode.Scalar) -> Bool { c.properties.isUppercase }

    /// `str.lower()`: full lowercase mapping, with Python's Final_Sigma rule for "Σ".
    static func lower(_ s: Scalars) -> Scalars {
        var out = Scalars()
        out.reserveCapacity(s.count)
        for (i, c) in s.enumerated() {
            if c.value == 0x3A3 {
                out.append(Unicode.Scalar(finalSigma(s, i) ? 0x3C2 : 0x3C3)!)
            } else {
                out.append(contentsOf: c.properties.lowercaseMapping.unicodeScalars)
            }
        }
        return out
    }

    private static func finalSigma(_ s: Scalars, _ i: Int) -> Bool {
        var j = i - 1
        while j >= 0, s[j].properties.isCaseIgnorable { j -= 1 }
        var final = j >= 0 && s[j].properties.isCased
        if final && i + 1 < s.count {
            j = i + 1
            while j < s.count, s[j].properties.isCaseIgnorable { j += 1 }
            final = j == s.count || !s[j].properties.isCased
        }
        return final
    }

    /// `str.upper()`: full uppercase mapping per code point.
    static func upper(_ s: Scalars) -> Scalars {
        s.flatMap { Array($0.properties.uppercaseMapping.unicodeScalars) }
    }

    /// `str.casefold()`: Unicode full case folding. Foundation's case-insensitive folding
    /// matches Python except that Cherokee folds to uppercase and the Cyrillic small letter
    /// variants U+1C80–U+1C88 fold to their plain letters.
    static func casefold(_ s: Scalars) -> Scalars {
        var out = Scalars()
        out.reserveCapacity(s.count)
        for c in s {
            let v = c.value
            switch v {
            case 0x13A0...0x13F5:
                out.append(c)
            case 0x13F8...0x13FD:
                out.append(Unicode.Scalar(v - 8)!)
            case 0xAB70...0xABBF:
                out.append(Unicode.Scalar(v - 0xAB70 + 0x13A0)!)
            case 0x1C80...0x1C88:
                let plain: [UInt32] = [0x432, 0x434, 0x43E, 0x441, 0x442, 0x442, 0x44A, 0x463, 0xA64B]
                out.append(Unicode.Scalar(plain[Int(v - 0x1C80)])!)
            default:
                if v < 0x80 {
                    out.append((0x41...0x5A).contains(v) ? Unicode.Scalar(v + 32)! : c)
                } else {
                    out.append(contentsOf: String(c).folding(options: [.caseInsensitive], locale: nil).unicodeScalars)
                }
            }
        }
        return out
    }

    /// `str.split()` without arguments: runs of whitespace separate, empty parts are dropped.
    static func split(_ s: Scalars) -> [Scalars] {
        var parts: [Scalars] = []
        var current = Scalars()
        for c in s {
            if isSpace(c) {
                if !current.isEmpty { parts.append(current); current = [] }
            } else {
                current.append(c)
            }
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    /// `str.strip()` without arguments.
    static func strip(_ s: Scalars) -> Scalars {
        var start = 0, end = s.count
        while start < end, isSpace(s[start]) { start += 1 }
        while end > start, isSpace(s[end - 1]) { end -= 1 }
        return Array(s[start..<end])
    }

    static func strip(_ s: String) -> String { String(strip(s.scalars)) }

    /// `str.rstrip(chars)`.
    static func rstrip(_ s: Scalars, _ chars: String) -> Scalars {
        let set = Set(chars.unicodeScalars)
        var end = s.count
        while end > 0, set.contains(s[end - 1]) { end -= 1 }
        return Array(s[..<end])
    }

    /// `" ".join(parts)` style joining.
    static func join(_ parts: [Scalars], _ separator: String) -> Scalars {
        let sep = separator.scalars
        var out = Scalars()
        for (i, p) in parts.enumerated() {
            if i > 0 { out += sep }
            out += p
        }
        return out
    }

    /// `repr()` of a plain string, for error messages that quote user input like Python does.
    static func repr(_ s: String) -> String {
        let quote: Character = s.contains("'") && !s.contains("\"") ? "\"" : "'"
        var out = String(quote)
        for c in s.unicodeScalars {
            switch c {
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if Character(c) == quote { out += "\\" + String(c) }
                else if c.value < 0x20 || c.value == 0x7F { out += String(format: "\\x%02x", c.value) }
                else { out.unicodeScalars.append(c) }
            }
        }
        return out + String(quote)
    }
}
