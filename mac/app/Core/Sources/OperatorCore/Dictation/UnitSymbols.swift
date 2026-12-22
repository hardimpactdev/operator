import Foundation

/// Deterministic quantity formatting after cleanup. Cardinals become digits, with guards
/// for prose uses of "one"; exact round quantities may use K. Never rounds.
public enum UnitSymbols {
    private static let symbols: [String: String] = {
        var result: [String: String] = [:]
        func add(_ word: String, _ symbol: String) {
            result[word] = symbol
            result[word + "s"] = symbol
        }
        for (prefix, symbol) in [("", ""), ("kilo", "k"), ("mega", "M"), ("giga", "G"),
                                 ("tera", "T"), ("peta", "P"), ("kibi", "Ki"), ("mebi", "Mi"),
                                 ("gibi", "Gi"), ("tebi", "Ti")] {
            // Storage convention uses kB; the bit symbol stays distinct from the byte symbol.
            add(prefix + "byte", symbol + "B")
            // Bare "bits" also means pieces or tools. Keep it unless a technical prefix is present.
            if !prefix.isEmpty { add(prefix + "bit", symbol + "bit") }
        }
        for (word, symbol) in [("nanosecond", "ns"), ("microsecond", "µs"), ("millisecond", "ms"),
                               ("millimeter", "mm"), ("centimeter", "cm"), ("meter", "m"), ("kilometer", "km"),
                               ("millimetre", "mm"), ("centimetre", "cm"), ("metre", "m"), ("kilometre", "km"),
                               ("milligram", "mg"), ("gram", "g"), ("kilogram", "kg"),
                               ("milliliter", "mL"), ("liter", "L"), ("millilitre", "mL"), ("litre", "L"),
                               ("watt", "W"), ("kilowatt", "kW"), ("megawatt", "MW"),
                               ("volt", "V"), ("millivolt", "mV")] { add(word, symbol) }
        for (word, symbol) in [("hertz", "Hz"), ("kilohertz", "kHz"), ("megahertz", "MHz"), ("gigahertz", "GHz")] {
            result[word] = symbol
        }
        return result
    }()

    private static let unitWords = symbols.keys.sorted().map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
    /// After a unit word: not part of a longer word, a file name or a compound unit or rate.
    private static let unitEnd = #"(?![\p{L}\p{N}_'’/\\^−-]|\.[\p{L}\p{N}]|[ \t]+(?:per|squared|cubed|square|cubic|hours?|seconds?|minutes?)\b)"#
    private static let percentEnd = #"(?![\p{L}\p{N}_'’/\\^−-]|\.[\p{L}\p{N}])"#
    private static let number = #"[+−-]?(?:[0-9]+(?:[.,][0-9]+)*|[.,][0-9]+)(?:[eE][+−-]?[0-9]+)?"#

    private static let units = try! NSRegularExpression(pattern:
        #"(?<![\p{L}\p{N}_./\\,+−-])("# + number + #")[ \t\u00a0]+("# + unitWords + ")" + unitEnd,
        options: [.caseInsensitive])

    private static let percent = try! NSRegularExpression(pattern:
        #"(?<![\p{L}\p{N}_./\\,+−-])("# + number + #")[ \t\u00a0]+per[ \t]?cent"# + percentEnd,
        options: [.caseInsensitive])

    private static let ones = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                               "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen"]
    private static let tens = ["twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90]
    private static let scales = ["thousand": 1_000, "million": 1_000_000, "billion": 1_000_000_000]
    /// A run of number words right before a unit or "percent"; `value` decides how much of it is a number.
    private static let numberWords: NSRegularExpression = {
        let word = "(?:" + (ones + tens.keys.sorted() + scales.keys.sorted() + ["hundred", "a", "and", "point"]).joined(separator: "|") + ")"
        return try! NSRegularExpression(pattern:
            #"(?<![\p{L}\p{N}_'’./\\-])("# + word + #"(?:(?:[ \t]+|-)"# + word + #")*)(?=[ \t\u00a0]+(?:"# + unitWords + ")" + unitEnd
            + #"|[ \t\u00a0]+per[ \t]?cent"# + percentEnd + ")",
            options: [.caseInsensitive])
    }()

    private static let cardinals: NSRegularExpression = {
        let word = "(?:" + (ones + tens.keys.sorted() + scales.keys.sorted() + ["hundred", "a", "point"]).joined(separator: "|") + ")"
        // A prose conjunction starts another quantity. Only a scale/hundred can take numerical "and".
        let separator = #"(?:[ \t]+|-|(?:(?<=hundred)|(?<=thousand)|(?<=million)|(?<=billion))[ \t]+and[ \t]+)"#
        return try! NSRegularExpression(pattern:
            #"(?<![\p{L}\p{N}_'’./\\@#+−-])"# + word + "(?:" + separator + word + ")*"
            + #"(?![\p{L}\p{N}_'’@/\\−-]|\.[\p{L}\p{N}])"#, options: [.caseInsensitive])
    }()
    private static let quantities = try! NSRegularExpression(pattern:
        #"(?<![\p{L}\p{N}_'’./\\,:@#+−-])"# + number + #"(?![\p{L}\p{N}_'’@/\\−-]|[.:][\p{L}\p{N}]|,[0-9])"#)
    private static let integer = try! NSRegularExpression(pattern: #"^(?:[1-9][0-9]*|[1-9][0-9]{0,2}(?:,[0-9]{3})+)$"#)
    // "One" also stands in for a person or thing. Keep common pronoun/idiom contexts,
    // while allowing bare counts, conjunctions and quantities such as "one apple".
    private static let proseOneBefore = try! NSRegularExpression(pattern:
        #"\b(?:(?:no|each|every|the|this|that|which|either|neither|other|same|good|bad|nice|right|wrong|as|at)|one[ \t]+by|all[ \t]+for)[ \t]+$"#,
        options: [.caseInsensitive])
    private static let proseOneAfter = try! NSRegularExpression(pattern:
        #"^[ \t]+(?:of|another|after[ \t]+another|by[ \t]+one|in[ \t]+a|at[ \t]+a[ \t]+time|and[ \t]+(?:only|the[ \t]+same|all)|or[ \t]+(?:another|the[ \t]+other)|for[ \t]+all|slash(?:es)?|dash(?:es)?|colons?|commas?|backslash(?:es)?|underscores?|never|always|often|sometimes|can(?![ \t]+of\b)|(?:could|should|must|may|might|would|will|is|was|has|had|does|did)(?:n['’]t)?|who|whom|whose)\b"#,
        options: [.caseInsensitive])

    private static func isProseOne(_ source: NSString, _ range: NSRange) -> Bool {
        let before = source.substring(to: range.location)
        let after = source.substring(from: NSMaxRange(range))
        return proseOneBefore.firstMatch(in: before, range: NSRange(before.startIndex..., in: before)) != nil
            || proseOneAfter.firstMatch(in: after, range: NSRange(after.startIndex..., in: after)) != nil
    }
    private static let identifierBefore = try! NSRegularExpression(pattern:
        #"\b(?:version|model|build|serial|account|phone|telephone|call|pin|id|identifier|code|zip|postal|port|invoice|order|reference|ticket|issue|room|flight|route|chapter|page|section|year|since|during|catch|january|february|march|april|may|june|july|august|september|october|november|december)(?:[ \t]+(?:number|no\.?|id|code))?[ \t:#=]*$"#,
        options: [.caseInsensitive])
    private static let technicalAfter: NSRegularExpression = {
        let words = (Array(symbols.keys) + Array(symbols.values) + ["percent", "per", "cent", "seconds", "second", "minutes", "minute", "hours", "hour", "days", "day", "rpm", "dpi", "fps", "degrees"])
            .sorted().map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        return try! NSRegularExpression(pattern: #"^[ \t\u00a0]*(?:[%‰°]|(?:"# + words + #")(?![\p{L}]))"#, options: [.caseInsensitive])
    }()

    /// Context labels and adjoining numeric fields make a quantity ambiguous. Four-digit
    /// year-like cardinals stay exact even without a date label; this deliberately favors safety.
    private static func isQuantity(_ source: NSString, _ range: NSRange) -> Bool {
        let before = source.substring(to: range.location)
        let after = source.substring(from: NSMaxRange(range))
        return identifierBefore.firstMatch(in: before, range: NSRange(before.startIndex..., in: before)) == nil
            && before.range(of: #"[0-9][ \t()]+$|[=<>][ \t]*$"#, options: .regularExpression) == nil
            && after.range(of: #"^[ \t()]+[0-9]|^[ \t]*(?:(?:of[ \t]+)?(?:january|february|march|april|may|june|july|august|september|october|november|december)|AD|BC|BCE|CE)\b"#, options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// The digits of number words ("one hundred and five" → "105", "two point five" → "2.5"), or nil
    /// when the words are not one well-formed number.
    static func value(_ words: [String]) -> String? {
        var total = 0, group = 0, last = "", lastScale = Int.max, decimals: String?
        for (index, word) in words.enumerated() {
            let next = index + 1 < words.count ? words[index + 1] : nil
            if let digits = decimals {
                guard let digit = ones.firstIndex(of: word), digit < 10 else { return nil }
                decimals = digits + String(digit)
            } else if word == "a" {
                guard index == 0, let next, next == "hundred" || scales[next] != nil else { return nil }
                group = 1
            } else if word == "and" {
                guard last == "hundred" || scales[last] != nil, let next, ones.contains(next) || tens[next] != nil else { return nil }
            } else if word == "point" {
                guard !last.isEmpty, last != "and", next != nil else { return nil }
                decimals = ""
            } else if let small = ones.firstIndex(of: word) {
                guard last.isEmpty || last == "a" || last == "and" || last == "hundred" || scales[last] != nil
                        || (tens[last] != nil && small > 0 && small < 10) else { return nil }
                group += small
            } else if let ten = tens[word] {
                guard group % 100 == 0 else { return nil }
                group += ten
            } else if word == "hundred" {
                guard group > 0, group < 100 else { return nil }
                group *= 100
            } else if let scale = scales[word] {
                guard group > 0, scale < lastScale else { return nil }
                total += group * scale
                group = 0
                lastScale = scale
            } else {
                return nil
            }
            last = word
        }
        guard !last.isEmpty, last != "and", last != "a", decimals != "" else { return nil }
        return String(total + group) + (decimals.map { "." + $0 } ?? "")
    }

    // Unclosed quotes/code protect the remaining text as well, including during streaming.
    private static let protected = try! NSRegularExpression(pattern:
        #"(?s)`[^`]*(?:`|$)|"[^"]*(?:"|$)|“[^”]*(?:”|$)|‘(?:[^’]|(?<=[\p{L}])’(?=[\p{L}]))*(?:’|$)|(?<![\p{L}\p{N}])'(?:[^']|(?<=[\p{L}])'(?=[\p{L}]))*(?:'|$)|(?:https?://|www\.)\S+|(?m:^[ \t]{4,}[^\n]*)"#)

    /// `units`: Settings → Abbreviate units (number words, units, percents, thousands, digit runs).
    /// `spokenPunctuation`: Settings → Spoken punctuation ("dot" versions, slash, dash, colon, comma,
    /// backslash, underscore). Off leaves those words as spoken.
    public static func format(_ text: String, units: Bool = true, spokenPunctuation: Bool = true) -> String {
        guard units else { return spokenPunctuation ? slashes(marks(versions(text))) : text }
        let digits = replace(numberWords, in: text) { source, match in
            // The longest well-formed number that ends at the unit: "one of the three" keeps "one of the".
            let run = source.substring(with: match.range(at: 1))
            let words = run.lowercased().split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "-" }).map(String.init)
            guard let start = words.indices.first(where: { value(Array(words[$0...])) != nil }),
                  let number = value(Array(words[start...])),
                  start == 0 || words[start - 1] != "point" else { return nil }
            return String(run[..<keepIndex(run, words: start)]) + number
        }
        let percents = replace(percent, in: digits) { source, match in source.substring(with: match.range(at: 1)) + "%" }
        let abbreviated = replace(Self.units, in: percents) { source, match in
            symbols[source.substring(with: match.range(at: 2)).lowercased()].map { source.substring(with: match.range(at: 1)) + " " + $0 }
        }
        let standalone = replace(cardinals, in: abbreviated) { source, match in
            let words = source.substring(with: match.range).lowercased()
                .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "-" }).map(String.init)
            // Articles remain prose outside unit quantities; only standalone "one" needs
            // the pronoun guard ("the one hundred items" still contains a numeric cardinal).
            guard words.first != "a", !(words == ["one"] && isProseOne(source, match.range)) else { return nil }
            guard !words.contains("point"), let digits = value(words), let amount = Int(digits),
                  !(1000...2999).contains(amount), isQuantity(source, match.range) else { return nil }
            // A number word beside a spoken mark stays a word, so the mark never joins it ("five dash six").
            if spokenPunctuation, matches(markWordBefore, source.substring(to: match.range.location))
                || matches(markWordAfter, source.substring(from: NSMaxRange(match.range))) { return nil }
            return digits
        }
        // Versions before the quantity pass, so "1 dot 0 dot 3000" never becomes "1.0 dot 3K". Marks after the digit
        // runs ("8 0 0 dash 5 5 5" → "800-555"); a number beside a spoken mark never becomes K ("3000 dash 4000").
        let thousands = replace(quantities, in: spokenPunctuation ? versions(standalone) : standalone) { source, match in
            let digits = source.substring(with: match.range)
            guard integer.firstMatch(in: digits, range: NSRange(digits.startIndex..., in: digits)) != nil,
                  let amount = Int(digits.replacingOccurrences(of: ",", with: "")),
                  amount >= 3000, amount % 1000 == 0, isQuantity(source, match.range) else { return nil }
            let before = source.substring(to: match.range.location), after = source.substring(from: NSMaxRange(match.range))
            guard technicalAfter.firstMatch(in: after, range: NSRange(after.startIndex..., in: after)) == nil else { return nil }
            if spokenPunctuation, matches(markWordBefore, before) || matches(markWordAfter, after) { return nil }
            if amount >= 1_000_000_000, amount % 1_000_000_000 == 0 { return "\(amount / 1_000_000_000)B" }
            if amount >= 1_000_000, amount % 1_000_000 == 0 { return "\(amount / 1_000_000)M" }
            return "\(amount / 1000)K"
        }
        let runs = digitRuns(thousands)
        return spokenPunctuation ? slashes(marks(runs)) : runs
    }

    // MARK: Versions (before the quantity pass), digit runs and slashes (after it, so their digits never become K)

    private static let digitWords = Array(ones[0..<10])
    /// One version component: digits (also already dotted, "0.5"), or a number word up to ninety-nine.
    private static let component = #"(?:[0-9]+(?:\.[0-9]+)*|(?:"# + tens.keys.sorted().joined(separator: "|") + #")(?:[ -](?:"#
        + ones[1..<10].joined(separator: "|") + #"))?\b|(?:"# + ones.joined(separator: "|") + #")\b)"#
    /// "zero dot five dot six" / "0 dot 5 dot 6" / "v0 dot 5 dot 6" → "0.5.6" / "v0.5.6". Atomic, so a version
    /// that runs into a suffix ("0 dot 5 dot 6-rc1") stays whole instead of half formatted.
    private static let version = try! NSRegularExpression(pattern:
        #"(?<![\p{L}\p{N}_'’./\\@#+−-])(?>(v(?=[0-9]))?"# + component + #"(?:[ \t]+dot[ \t]+"# + component + ")+)"
        + #"(?![\p{L}\p{N}_'’@/\\−-]|\.[\p{L}\p{N}])"#, options: [.caseInsensitive])
    private static let dottedDigits = try! NSRegularExpression(pattern: #"^[0-9]+(?:\.[0-9]+)*$"#)
    private static let versionDot = try! NSRegularExpression(pattern: #"[ \t]+dot[ \t]+"#, options: [.caseInsensitive])
    /// A version whose start the lookbehind refused ("Qwen3 dot 5 dot 4") must not format its tail ("5 dot 4").
    private static let dotBefore = try! NSRegularExpression(pattern: #"\bdot[ \t]+$"#, options: [.caseInsensitive])

    static func versions(_ text: String) -> String {
        replace(version, in: text) { source, match in
            let before = source.substring(to: match.range.location)
            guard dotBefore.firstMatch(in: before, range: NSRange(before.startIndex..., in: before)) == nil else { return nil }
            let prefix = match.range(at: 1).location == NSNotFound ? "" : source.substring(with: match.range(at: 1))
            let whole = String(source.substring(with: match.range).dropFirst(prefix.count)) as NSString
            var parts: [String] = []
            var start = 0
            for dot in versionDot.matches(in: whole as String, range: NSRange(location: 0, length: whole.length)) {
                parts.append(whole.substring(with: NSRange(location: start, length: dot.range.location - start)))
                start = NSMaxRange(dot.range)
            }
            parts.append(whole.substring(from: start))
            var digits: [String] = []
            for part in parts {
                if dottedDigits.firstMatch(in: part, range: NSRange(part.startIndex..., in: part)) != nil { digits.append(part); continue }
                let words = part.lowercased().split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init)
                guard let value = value(words) else { return nil }
                digits.append(value)
            }
            return prefix + digits.joined(separator: ".")
        }
    }

    /// A maximal run of numbers (digits, also grouped "1,000", or number words) separated by spaces or commas.
    /// Atomic, so a run that ends in a number it cannot join stays whole.
    private static let numberRun: NSRegularExpression = {
        let token = #"(?:[0-9]+(?:[.,][0-9]+)*|(?:"# + (ones + tens.keys.sorted() + ["hundred"] + scales.keys.sorted()).joined(separator: "|") + #")\b)"#
        return try! NSRegularExpression(pattern:
            #"(?<![\p{L}\p{N}_'’./\\@#+−-])(?>"# + token + #"(?:,?[ \t]+"# + token + ")+)"
            + #"(?![\p{L}\p{N}_'’@/\\−-]|\.[\p{L}\p{N}]|,[0-9])"#, options: [.caseInsensitive])
    }()
    /// After a comma-separated run: more list items ("1, 2, 4, 8, and 16") or a unit ("1, 2, 4, 8 GB") make it a list,
    /// but not a second digit run ("6, 7, 5, 6 and 6, 7, 7, 1").
    private static let listAfter: NSRegularExpression = {
        let digit = #"(?:[0-9](?![0-9]|[.,][0-9])|(?:"# + digitWords.joined(separator: "|") + #")\b)"#
        return try! NSRegularExpression(pattern:
            #"^,?[ \t]+(?:and|or)[ \t]+(?!"# + digit + #"(?:,?[ \t]+"# + digit + #"){2,})(?:[0-9]|(?:"#
            + (ones + tens.keys.sorted()).joined(separator: "|") + #")\b)"#, options: [.caseInsensitive])
    }()
    /// Between the tokens of a run: "1,5, 2,5" splits into "1,5" and "2,5", never at a decimal comma.
    private static let runSeparator = try! NSRegularExpression(pattern: #",?[ \t]+"#)

    /// Digits spoken one by one ("seven five three two", "six, seven, five, six") → "7532". Only runs
    /// of single digits: at least three without commas or four with them, and never a counting run
    /// ("one, two, three, four", "three two one"). "five, five, two" stays a list.
    static func digitRuns(_ text: String) -> String {
        replace(numberRun, in: text) { source, match in
            let run = source.substring(with: match.range)
            let lower = run.lowercased() as NSString
            var tokens: [String] = []
            var start = 0
            for separator in runSeparator.matches(in: lower as String, range: NSRange(location: 0, length: lower.length)) {
                tokens.append(lower.substring(with: NSRange(location: start, length: separator.range.location - start)))
                start = NSMaxRange(separator.range)
            }
            tokens.append(lower.substring(from: start))
            var digits: [Int] = []
            for token in tokens {
                if let digit = digitWords.firstIndex(of: token) { digits.append(digit) }
                else if token.count == 1, let digit = Int(token) { digits.append(digit) }
                else { return nil }
            }
            guard digits.count >= (run.contains(",") ? 4 : 3) else { return nil }
            if run.contains(",") {
                let after = source.substring(from: NSMaxRange(match.range))
                let range = NSRange(after.startIndex..., in: after)
                if listAfter.firstMatch(in: after, range: range) != nil || technicalAfter.firstMatch(in: after, range: range) != nil { return nil }
            }
            let steps = Set(zip(digits, digits.dropFirst()).map { $1 - $0 })
            guard steps != [1], steps != [-1] else { return nil }
            return digits.map(String.init).joined()
        }
    }

    /// "feature slash login" → "feature/login", "sign-in slash sign-up" → "sign-in/sign-up"; also the recognizer's
    /// "endpointslash operations", "operations/slash families" and cleanup's "virtualization, slash container". Words
    /// around "slash" that make it a noun or verb keep it ("add slash commands", "or slash the", "don't slash prices"),
    /// and so does a comma after a sentence's first word ("Yes, slash commands", "VMs, slash containers").
    private static let slash = try! NSRegularExpression(pattern:
        #"(?<![\p{L}\p{N}_'’])([\p{L}\p{N}]+(?:[_-][\p{L}\p{N}]+)*)(?:,?[ \t]+slash,?|(slash)|/[ \t]*slash)[ \t]+(?!slash\b)(?=([\p{L}\p{N}]+))"#,
        options: [.caseInsensitive])
    private static let sentenceStart = try! NSRegularExpression(pattern: #"(?:^|[.!?:;\n][ \t]*)$"#)
    private static let slashKeeps: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "my", "your", "our", "their", "his", "her", "its",
        "no", "any", "each", "every", "one", "type", "typed", "typing", "press", "pressed", "hit", "use", "used", "using",
        "with", "without", "forward", "back", "double", "single", "trailing", "leading", "of", "to", "in", "on", "at",
        "for", "by", "from", "as", "is", "are", "was", "were", "be", "i", "you", "we", "they", "he", "she", "it", "who",
        "will", "would", "can", "could", "should", "must", "might", "may", "did", "do", "does", "not", "just", "via",
        "slash", "or", "and", "but", "if", "when", "so", "then",
    ]
    /// Words after "slash" that make it a noun or verb: "slash command", "slash the budget".
    private static let slashKeepsAfter: Set<String> = [
        "command", "commands", "character", "characters", "key", "keys", "the", "a", "an", "my", "our", "your", "their", "its",
    ]

    static func slashes(_ text: String) -> String {
        replace(slash, in: text) { source, match in
            let left = source.substring(with: match.range(at: 1))
            // "backslash" is its own mark (`marks`); prose "a backslash here" is not "a back/here".
            if match.range(at: 2).location != NSNotFound, left.lowercased().hasSuffix("back") { return nil }
            let before = source.substring(to: match.range.location)
            if source.substring(with: match.range).contains(","),
               sentenceStart.firstMatch(in: before, range: NSRange(before.startIndex..., in: before)) != nil { return nil }
            let word = left.lowercased(), right = source.substring(with: match.range(at: 3)).lowercased()
            if slashKeepsAfter.contains(right) { return nil }
            // "and slash or" is the one conjunction pair that means "and/or".
            if slashKeeps.contains(word), !(word == "and" && right == "or") { return nil }
            return left + "/"
        }
    }

    /// The other spoken marks (dash, colon, comma, backslash, underscore), joined without spaces between two tokens.
    /// One rule for every mark: it joins only when the right side is a number or a code token, or the left side is
    /// a code token ("5 dash 6" → "5-6", "base colon 5" → "base:5", "127.0.0.1 colon 3000" → "127.0.0.1:3000").
    /// A code token has `_ / . : \`; a hyphen, a digit+letter mix or a number alone on the left is not one
    /// ("40-yard dash time", "python3 dash m", "stage 4 colon cancer"). comma joins only two numbers ("3 comma 5").
    /// Two plain words never join ("foo backslash bar", "my underscore var"), and commas around a mark keep it prose.
    /// Chains join step by step: "user underscore id colon 5" → "user underscore id:5" → "user_id:5".
    /// A spoken number word on either side never joins ("nine colon thirty", "page twenty-one dash twenty-two");
    /// the number passes leave a word beside a mark as a word, so no word+digit hybrid appears.
    private static let markToken = #"[\p{L}\p{N}]+(?:[_\-/.:\\][\p{L}\p{N}]+)*"#
    private static let mark = try! NSRegularExpression(pattern:
        #"(?<![\p{L}\p{N}_'’./:\\-])("# + markToken + #")[ \t]+(dash|colon|comma|backslash|underscore)[ \t]+"#
        + #"(?!(?:dash|colon|comma|backslash|underscore|slash)\b)(?=("# + markToken + "))", options: [.caseInsensitive])
    private static let markSymbols = ["dash": "-", "colon": ":", "comma": ",", "backslash": "\\", "underscore": "_"]
    /// Words before a mark that keep it prose even beside a number: "Now colon 5", "one dash 2", "to underscore 3".
    private static let markKeeps = slashKeeps.union([
        "dash", "colon", "comma", "backslash", "underscore", "now", "em", "en", "m", "n", "semi", "mad", "add", "added", "adding", "insert", "put",
        "remove", "removed", "delete", "need", "needs", "want", "missing", "extra", "like", "also", "here", "there",
        "me", "him", "us", "them",
    ])
    private static let markWordBefore = try! NSRegularExpression(pattern: #"\b(?:dash|colon|comma|backslash|underscore)[ \t]+$"#, options: [.caseInsensitive])
    private static let markWordAfter = try! NSRegularExpression(pattern: #"^[ \t]+(?:dash|colon|comma|backslash|underscore)\b"#, options: [.caseInsensitive])
    private static let bareNumber = try! NSRegularExpression(pattern: #"^[0-9]+$"#)
    private static let codeShape = try! NSRegularExpression(pattern: #"[_/.:\\]"#)
    private static let markNumberWords = Set(ones + tens.keys + scales.keys + ["hundred", "point", "and"])
    /// "five", "twenty-one", "thousand", "point": a spoken number word (hyphenated compounds too).
    private static func isNumberWord(_ token: String) -> Bool {
        token.lowercased().split(separator: "-").allSatisfy { markNumberWords.contains(String($0)) }
    }

    private static func matches(_ pattern: NSRegularExpression, _ text: String) -> Bool {
        pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func marks(_ text: String) -> String {
        var current = text
        // Each pass may make a neighbor a code token ("id:5"); a chain settles in a few passes.
        for _ in 0..<8 {
            let next = marksPass(current)
            if next == current { break }
            current = next
        }
        return current
    }

    private static func marksPass(_ text: String) -> String {
        replace(mark, in: text) { source, match in
            let left = source.substring(with: match.range(at: 1)), right = source.substring(with: match.range(at: 3))
            let name = source.substring(with: match.range(at: 2)).lowercased()
            let leftNumber = matches(bareNumber, left), rightNumber = matches(bareNumber, right)
            if isNumberWord(left) || isNumberWord(right) { return nil }
            if name == "comma" {
                guard leftNumber, rightNumber else { return nil }
            } else {
                guard rightNumber || matches(codeShape, right) || matches(codeShape, left) else { return nil }
                if markKeeps.contains(left.lowercased()) { return nil }
            }
            return markSymbols[name].map { left + $0 }
        }
    }

    /// Where the `count`-th word of `run` starts (words split at spaces, tabs and hyphens).
    private static func keepIndex(_ run: String, words count: Int) -> String.Index {
        var seen = 0, inWord = false
        for index in run.indices {
            let separator = run[index] == " " || run[index] == "\t" || run[index] == "-"
            if !separator && !inWord {
                if seen == count { return index }
                seen += 1
            }
            inWord = !separator
        }
        return run.endIndex
    }

    /// Each match outside quotes, code and links, replaced by `with` (nil keeps it).
    private static func replace(_ pattern: NSRegularExpression, in text: String,
                                with: (NSString, NSTextCheckingResult) -> String?) -> String {
        let source = text as NSString
        let whole = NSRange(location: 0, length: source.length)
        let excluded = protected.matches(in: text, range: whole).map(\.range)
        let output = NSMutableString(string: text)
        for match in pattern.matches(in: text, range: whole).reversed() {
            guard !excluded.contains(where: { NSIntersectionRange($0, match.range).length > 0 }),
                  let replacement = with(source, match) else { continue }
            output.replaceCharacters(in: match.range, with: replacement)
        }
        return output as String
    }
}
