import Foundation

/// Mechanical, language-specific substitutions before the existing Qwen cleanup pass.
/// Deliberately conservative: no broad substring matching or anatomical-word blacklist.
/// Unknown words/languages stay unchanged. Longer phrases take precedence over single words.
enum ProfanityFilter {
    private struct Rule {
        let expression: NSRegularExpression
        let replacement: String
    }
    private static let entries: [String: [(String, String)]] = [
        "en": [("for fuck's sake", ""), ("for fuck’s sake", ""), ("the fuck", ""),
               ("fucked up", "messed up"), ("fuck up", "mess up"), ("bullshit", "nonsense"),
               ("fucking", ""), ("motherfucking", ""), ("goddamn", ""), ("goddamned", ""),
               ("damn it", ""), ("dammit", ""), ("damned", ""), ("damn", ""),
               ("fuck", ""), ("shit", "mess"), ("shitty", "poor")],
        "nl": [("godverdomme", ""), ("godverdomst", ""), ("verdomme", ""), ("verdorie", ""),
               ("verdomde", ""), ("fucking", ""), ("fuck", ""), ("bullshit", "onzin"),
               ("kutmelding", "melding"), ("klotefout", "fout"), ("kut", ""), ("klote", ""), ("shit", "rotzooi")],
        "fr": [("putain de", ""), ("putains de", ""), ("putain", ""), ("bordel de merde", ""),
               ("bordel", ""), ("merde", "désordre")],
        "de": [("diesen Scheiß", "das"), ("den Scheiß", "das"), ("verdammter", ""),
               ("verdammte", ""), ("verdammtes", ""), ("verdammt", ""), ("Scheiße", "Mist"), ("Scheiß", "Mist")],
        "es": [("esta mierda de", "este"), ("una mierda", "un desastre"), ("puto", ""),
               ("puta", ""), ("putos", ""), ("putas", ""), ("joder", ""), ("coño", ""), ("mierda", "desastre")],
        "pt": [("porra", ""), ("caralho", ""), ("maldito", ""), ("maldita", ""), ("merda", "confusão")],
        "it": [("cazzo di", ""), ("cazzo", ""), ("porca miseria", ""), ("fottuto", ""),
               ("fottuta", ""), ("merda", "pasticcio")],
        "ar": [("اللعين", ""), ("اللعينة", ""), ("الملعون", ""), ("الملعونة", "")],
        "ja": [("クソ", ""), ("くそったれ", ""), ("くそ", "")],
        "zh": [("他妈的", ""), ("他媽的", ""), ("他娘的", "")],
        "ko": [("씨발", ""), ("씨팔", "")],
        "el": [("γαμημένος", ""), ("γαμημένη", ""), ("γαμημένο", ""), ("γαμώτο", "")],
        "pl": [("kurwa", ""), ("kurwa mać", ""), ("pierdolony", ""), ("pierdolona", ""), ("pierdolone", "")],
        "vi": [("đụ má", ""), ("địt mẹ", ""), ("đéo", "không")],
        "hi": [("साला", ""), ("साली", "")],
        "ru": [("блядь", ""), ("блять", ""), ("сука", ""), ("ёбаный", ""), ("ебаный", "")],
        "uk": [("блядь", ""), ("блять", ""), ("сука", ""), ("їбаний", "")],
        "tr": [("amına koyayım", ""), ("siktir", ""), ("siktiğimin", "")],
        "sv": [("för fan", ""), ("jävla", ""), ("jävlar", ""), ("helvete", "")],
        "da": [("for fanden", ""), ("fandens", ""), ("for helvede", "")],
        "no": [("for faen", ""), ("faen", ""), ("jævla", "")],
        "fi": [("vittu", ""), ("perkele", ""), ("saatana", "")],
        "cs": [("kurva", ""), ("zasraný", ""), ("zasraná", ""), ("zasrané", "")],
        "hu": [("baszd meg", ""), ("bazdmeg", ""), ("kibaszott", "")],
        "ro": [("futu-i", ""), ("futuți", "")],
        "id": [("bangsat", ""), ("bajingan", "")],
    ]
    static var languages: Set<String> { Set(entries.keys) }
    private static let rules: [String: [Rule]] = entries.mapValues { entries in
        entries.sorted { $0.0.count > $1.0.count }.map { from, to in
            let unspaced = from.unicodeScalars.contains { (0x3040...0x30ff).contains($0.value) || (0x4e00...0x9fff).contains($0.value) }
            let word = NSRegularExpression.escapedPattern(for: from)
            let boundary = #"[\p{L}\p{M}\p{N}_]"#
            let pattern = unspaced ? word : "(?<!" + boundary + ")" + word + "(?!" + boundary + ")"
            return Rule(expression: try! NSRegularExpression(pattern: pattern, options: .caseInsensitive), replacement: to)
        }
    }
    private static let protected = try! NSRegularExpression(pattern:
        #"(?s)`[^`]*(?:`|$)|"[^"]*(?:"|$)|„[^“]*(?:“|$)|“[^”]*(?:”|$)|«[^»]*(?:»|$)|「[^」]*(?:」|$)|『[^』]*(?:』|$)|‘(?:[^’]|(?<=[\p{L}])’(?=[\p{L}]))*(?:’|$)|(?<![\p{L}\p{N}])'(?:[^']|(?<=[\p{L}])'(?=[\p{L}]))*(?:'|$)|(?:https?://|www\.)\S+|[\p{L}\p{N}_./-]*[/@_][\p{L}\p{N}_./@-]+"#)

    static func clean(_ source: String, language: String, terms: [String] = []) -> String {
        let language = language.lowercased().split(separator: "-").first.map(String.init) ?? language
        guard let rules = rules[language] else { return source }
        let full = NSRange(source.startIndex..., in: source)
        let literals = protected.matches(in: source, range: full).map(\.range)
            + terms.flatMap { EditMap.matches($0, in: source, anyCase: true).map { NSRange($0, in: source) } }
        var edits: [(NSRange, String)] = []
        for rule in rules {
            for match in rule.expression.matches(in: source, range: full) {
                guard !(literals + edits.map { $0.0 }).contains(where: { NSIntersectionRange($0, match.range).length > 0 }) else { continue }
                var replacement = rule.replacement
                guard let range = Range(match.range, in: source) else { continue }
                if source[range].first?.isUppercase == true, !replacement.isEmpty {
                    replacement = replacement.prefix(1).uppercased() + replacement.dropFirst()
                }
                edits.append((match.range, replacement))
            }
        }
        guard !edits.isEmpty else { return source }
        let result = NSMutableString(string: source)
        for (originalRange, replacement) in edits.sorted(by: { $0.0.location > $1.0.location }) {
            let current = result as String
            var range = Range(originalRange, in: current)!
            if replacement.isEmpty {
                var left = range.lowerBound, right = range.upperBound
                while left > current.startIndex, current[current.index(before: left)] == " " { left = current.index(before: left) }
                while right < current.endIndex, current[right] == " " { right = current.index(after: right) }
                if left > current.startIndex, ",;:".contains(current[current.index(before: left)]),
                   right == current.endIndex || ".!?。！？".contains(current[right]) {
                    range = current.index(before: left)..<right
                } else if range.lowerBound == current.startIndex {
                    while right < current.endIndex, ",.!?;: ".contains(current[right]) { right = current.index(after: right) }
                    range = range.lowerBound..<right
                } else if right == current.endIndex || ".!?。！？".contains(current[right]) {
                    range = left..<right
                } else if current[current.index(before: range.lowerBound)] == " " {
                    range = range.lowerBound..<right
                }
            }
            result.replaceCharacters(in: NSRange(range, in: current), with: replacement)
        }
        var text = (result as String).trimmingCharacters(in: .whitespacesAndNewlines)
        if edits.contains(where: { $0.0.location == 0 && $0.1.isEmpty }) {
            if source.first?.isUppercase == true { text = text.prefix(1).uppercased() + text.dropFirst() }
        }
        return text.contains(where: { $0.isLetter || $0.isNumber }) ? text : ""
    }

    static func reference(_ reference: String, language: String) -> String {
        reference + "Language: " + String(language.prefix(32)).filter { $0.isLetter || $0 == "-" } + "\n"
    }

    /// Splits a trailing `Language: <lang>\n` line from the cached `Reference:` prefix so
    /// `prepareCleanup` can prefill `Reference:` during recording even when `language == "auto"`
    /// and code-switching dictations keep reusing the cached `Reference:` KV prefix.
    static func splitReference(_ reference: String) -> (prefix: String, language: String) {
        if reference.hasPrefix("Language: ") { return ("", reference) }
        guard let range = reference.range(of: "\nLanguage: ", options: .backwards) else {
            return (reference, "")
        }
        let splitAt = reference.index(after: range.lowerBound)
        return (String(reference[..<splitAt]), String(reference[splitAt...]))
    }
}
