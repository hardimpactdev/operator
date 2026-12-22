import Foundation

/// Dictionary term fix (request field `termFix`): a deterministic, model-free
/// match of transcript words that closely resemble a Dictionary word in spelling and sound
/// ("quen" ≈ "Qwen", "towery" ≈ "Tauri", "fork smith" ≈ "Forksmith", "Larival" ≈ "Laravel").
/// It only **proposes** (replacements must be context-aware): its matches join
/// the shortlist's proposals (Text/TermDecision.swift), and Qwen decides each from the sentence.
/// Nothing is replaced without Qwen.
///
/// The match, conservative by design:
/// - Spans of one to three words, separated only by spaces, are compared with each Dictionary
///   word (phrases of up to three words). The longest span wins; each word matches at most once.
/// - Same letters (ignoring case, spaces, hyphens and accents), except a single common
///   word whose only change would be its case ("rooms" stays "rooms": it may be the plain word).
///   Joined spans need at least 6 letters ("in it" never becomes "Init").
/// - Similar sound: the consonant skeletons (`skeleton`) must start alike and differ by at most one
///   sound for single words and terms of four or more consonant sounds, by none otherwise (several
///   words also need a word that is not common, and none that is a Dictionary word); the spelling must
///   be similar with vowel changes counted half (`similarity` ≥ 0.6) and of comparable length
///   (2/3 to 3/2). Acronyms ("RMS") and compounds that contain a Dictionary word ("operator-dev") stay.
///   Never a common English or Dutch word (the 20,000 most common plus stop words),
///   another Dictionary word, a word under 3 letters, or a word with digits. One exception
///   for names: a capitalized word inside a sentence that is not among the 5,000 most common words
///   matches when its sounds equal the term's and it starts with the same letter ("Quinn" ≈ "Qwen").
enum TermFix {
    struct Change: Equatable {
        let heard: String
        let term: String
    }

    struct Term {
        let text: String
        let letters: [Character]
        let key: [Character]
        let words: Int
        let digits: Bool
    }

    /// Lowercase letters and digits without accents ("Fork-smith" → "forksmith").
    static func letters(_ s: String) -> [Character] {
        Array(s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil).lowercased())
            .filter { $0.isLetter || $0.isNumber }
    }

    static let soft: Set<Character> = ["e", "i", "y"]
    static let vowelish: Set<Character> = ["a", "e", "i", "o", "u", "y", "w", "h"]

    /// A consonant skeleton for comparing sound: vowels, w, h and y dropped; voiced and voiceless
    /// pairs merged (b/p, d/t, g/k, v/f, z/s); ph → f, ck/q/qu/hard c → k, soft c → s, soft g → j,
    /// x → ks, th → 0, sh/ch → x; repeats collapsed; a leading vowel kept as "a".
    static func skeleton(_ w: [Character]) -> [Character] {
        var out: [Character] = []
        var i = 0
        let n = w.count
        func next() -> Character? { i + 1 < n ? w[i + 1] : nil }
        while i < n {
            let c = w[i]
            var add: [Character] = []
            var step = 1
            switch c {
            case "p" where next() == "h": add = ["f"]; step = 2
            case "c" where next() == "k": add = ["k"]; step = 2
            case "c" where next() == "h", "s" where next() == "h": add = ["x"]; step = 2
            case "t" where next() == "h": add = ["0"]; step = 2
            case "q": add = ["k"]; step = next() == "u" ? 2 : 1
            case "c": add = [next().map { soft.contains($0) } == true ? "s" : "k"]
            case "g": add = [next().map { soft.contains($0) } == true ? "j" : "k"]
            case "k": add = ["k"]
            case "x": add = ["k", "s"]
            case "z", "s": add = ["s"]
            case "d", "t": add = ["t"]
            case "b", "p": add = ["p"]
            case "v", "f": add = ["f"]
            default:
                if vowelish.contains(c) { add = i == 0 && c != "h" && c != "w" ? ["a"] : [] } else { add = [c] }
            }
            for a in add where out.last != a { out.append(a) }
            i += step
        }
        return out
    }

    /// 1 - (edit distance / longer length), where substituting, adding or dropping a vowel (or w,
    /// h, y) costs half.
    static func similarity(_ a: [Character], _ b: [Character]) -> Double {
        if a.isEmpty || b.isEmpty { return 0 }
        func cost(_ c: Character) -> Double { vowelish.contains(c) ? 0.5 : 1 }
        var previous = [0.0]
        for c in b { previous.append(previous.last! + cost(c)) }
        for x in a {
            var row = [previous[0] + cost(x)]
            for (j, y) in b.enumerated() {
                let substitute = x == y ? 0 : (vowelish.contains(x) && vowelish.contains(y) ? 0.5 : 1)
                row.append(min(previous[j] + substitute, previous[j + 1] + cost(x), row[j] + cost(y)))
            }
            previous = row
        }
        return 1 - previous[b.count] / Double(max(a.count, b.count))
    }

    static func distance(_ a: [Character], _ b: [Character]) -> Int {
        var previous = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var row = [i + 1]
            for (j, y) in b.enumerated() { row.append(min(previous[j] + (x == y ? 0 : 1), previous[j + 1] + 1, row[j] + 1)) }
            previous = row
        }
        return previous[b.count]
    }

    static func terms(_ words: [String]) -> [Term] {
        var seen = Set<String>()
        var out: [Term] = []
        for raw in words {
            let text = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let l = letters(text)
            let count = text.split(separator: " ").count
            guard l.filter(\.isLetter).count >= 3, count <= 3, seen.insert(String(l)).inserted else { continue }
            out.append(Term(text: text, letters: l, key: skeleton(l), words: count, digits: l.contains { $0.isNumber }))
        }
        return out
    }

    /// First letters that sound alike (voiced and voiceless): Cohere writes "D3" for "T3".
    static let alikeFirst: [Character: Character] = ["d": "t", "t": "d", "b": "p", "p": "b", "g": "k", "k": "g", "v": "f", "f": "v", "z": "s", "s": "z"]

    /// Dictionary words too short for the sound rules that have a digit: one word of at most 6
    /// letters and digits, starting with a letter ("T3", "PM2", "M4").
    static func shortTerms(_ words: [String]) -> [(text: String, letters: [Character])] {
        words.compactMap { raw in
            let text = raw.trimmingCharacters(in: .whitespaces)
            let l = letters(text)
            guard !text.contains(" "), (2...6).contains(l.count), l.first?.isLetter == true, l.contains(where: \.isNumber),
                  l.filter(\.isLetter).count < 3, text.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
            return (text, l)
        }
    }

    /// The short term `word` sounds like: the same letters and digits except a sound-alike first
    /// letter (d/t, b/p, g/k, v/f, z/s), and the word has a digit too. Never another Dictionary word.
    static func short(_ word: String, _ shorts: [(text: String, letters: [Character])]) -> String? {
        guard !shorts.isEmpty, word.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        let l = letters(word)
        guard l.contains(where: \.isNumber), let first = l.first, !shorts.contains(where: { $0.letters == l }) else { return nil }
        return shorts.first { $0.letters.count == l.count && $0.letters.dropFirst().elementsEqual(l.dropFirst())
            && alikeFirst[first] == $0.letters.first }?.text
    }

    /// A word of the transcript: letters and digits with inner apostrophes or hyphens.
    struct Word {
        let range: Range<String.Index>
        let text: String
    }

    static func words(_ text: String) -> [Word] {
        var out: [Word] = []
        var i = text.startIndex
        while i < text.endIndex {
            guard text[i].isLetter || text[i].isNumber else { i = text.index(after: i); continue }
            var j = text.index(after: i)
            while j < text.endIndex {
                let c = text[j]
                if c.isLetter || c.isNumber { j = text.index(after: j); continue }
                let after = text.index(after: j)
                if "'’-".contains(c), after < text.endIndex, text[after].isLetter || text[after].isNumber { j = after; continue }
                break
            }
            out.append(Word(range: i..<j, text: String(text[i..<j])))
            i = j
        }
        return out
    }

    /// A match: the span of `text`, its replacement (the term with a kept possessive) and the change.
    struct Match {
        let range: Range<String.Index>
        let replacement: String
        let change: Change
    }

    /// The spans of `text` that match a Dictionary word, in order (proposals only: nothing is
    /// replaced here). `isCommon`: whether a word is a common English/Dutch word (Vocabulary's
    /// lists). `isVeryCommon`: whether a word is a stop word or among the 5,000 most common (the
    /// name exception; nil turns it off).
    static func matches(_ text: String, dictionary: [String], isCommon: (String) -> Bool,
                        isVeryCommon: ((String) -> Bool)? = nil) -> [Match] {
        let list = terms(dictionary)
        guard !list.isEmpty || !shortTerms(dictionary).isEmpty else { return [] }
        let exact = Set(list.map { String($0.letters) })
        let all = words(text)
        var replacements: [Match] = []
        let shorts = shortTerms(dictionary)
        var i = 0
        while i < all.count {
            // A short term with a digit ("T3"): one sound-alike first letter ("D3").
            if let term = short(all[i].text, shorts) {
                replacements.append(Match(range: all[i].range, replacement: term, change: Change(heard: all[i].text, term: term)))
                i += 1
                continue
            }
            var matched = false
            for k in stride(from: min(3, all.count - i), through: 1, by: -1) {
                let span = Array(all[i..<(i + k)])
                // Only spaces between the words of a span.
                if k > 1, !zip(span, span.dropFirst()).allSatisfy({ text[$0.range.upperBound..<$1.range.lowerBound].allSatisfy { $0 == " " } }) { continue }
                // A capitalized word inside a sentence (a name, as the recognizer wrote it).
                let inside = text[..<span[0].range.lowerBound].last(where: { !$0.isWhitespace && !"\"'“‘(".contains($0) })
                    .map { !".!?:\n".contains($0) } ?? false
                let name = k == 1 && inside && span[0].text.first?.isUppercase == true && isVeryCommon.map { !$0(span[0].text) } ?? false
                guard let (term, suffix) = match(span, list, exact: exact, isCommon: isCommon, name: name) else { continue }
                let range = span[0].range.lowerBound..<span[k - 1].range.upperBound
                let heard = String(text[range])
                let replacement = term.text + suffix
                if replacement != heard { replacements.append(Match(range: range, replacement: replacement, change: Change(heard: heard, term: term.text))) }
                i += k
                matched = true
                break
            }
            if !matched { i += 1 }
        }
        return replacements
    }

    private static func match(_ span: [Word], _ list: [Term], exact: Set<String>, isCommon: (String) -> Bool, name: Bool) -> (Term, String)? {
        // A possessive 's on the last word stays: "Larival's" → "Laravel's".
        var texts = span.map(\.text)
        var suffix = ""
        if let last = texts.last, last.count > 3, last.hasSuffix("'s") || last.hasSuffix("’s") {
            suffix = String(last.suffix(2))
            texts[texts.count - 1] = String(last.dropLast(2))
        }
        let candidate = letters(texts.joined())
        let k = span.count
        guard candidate.filter(\.isLetter).count >= 3 else { return nil }
        // Same letters as a Dictionary word.
        if let term = list.first(where: { $0.letters == candidate }) {
            if k == 1 {
                // A common word that differs only in case stays ("rooms", "orbit").
                return isCommon(texts[0]) ? nil : (term, suffix)
            }
            return candidate.count >= 6 && k <= term.words + 2 ? (term, suffix) : nil
        }
        // Similar sound. Never a word that is another Dictionary word, a common word, or has digits.
        if exact.contains(String(candidate)) || candidate.contains(where: { $0.isNumber }) { return nil }
        let common = k == 1 && isCommon(texts[0])
        if common && !name { return nil }
        // Acronyms ("RMS") and compounds with a Dictionary word in them ("operator-dev") stay.
        if texts.contains(where: { w in w.count >= 2 && w.allSatisfy { !$0.isLetter || $0.isUppercase } }) { return nil }
        if texts.contains(where: { w in w.split(whereSeparator: { "-'’".contains($0) }).contains { exact.contains(String(letters(String($0)))) } }) {
            return nil
        }
        // Several words: the same sounds exactly, and no word that is a Dictionary word by itself
        // ("Statamic API" stays two words).
        if k > 1 && (candidate.count < 6 || texts.allSatisfy(isCommon) || texts.contains { exact.contains(String(letters($0))) }) { return nil }
        let key = skeleton(candidate)
        var best: (term: Term, distance: Int, similarity: Double)?
        for term in list where !term.digits && k <= term.words + 2 {
            guard term.key.count >= 2, key.first == term.key.first else { continue }
            let ratio = Double(candidate.count) / Double(term.letters.count)
            // 2/3 exactly: "Milo" (4 letters) ≈ "Mealou" (6).
            guard ratio >= 2.0 / 3.0 - 1e-9, ratio <= 1.5 else { continue }
            let d = distance(key, term.key)
            guard d <= (k == 1 && !common && term.key.count >= 4 ? 1 : 0) else { continue }
            // A common word (the name rule) also starts with the term's letter ("Ken" stays).
            if common && candidate.first != term.letters.first { continue }
            let s = similarity(candidate, term.letters)
            guard s >= 0.6 else { continue }
            if best == nil || d < best!.distance || (d == best!.distance && s > best!.similarity) { best = (term, d, s) }
        }
        return best.map { ($0.term, suffix) }
    }
}
