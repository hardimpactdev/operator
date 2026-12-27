import Foundation

/// Word comparison shared by Dictionary suggestions and the archive's observed edits.
enum SpokenWords {
    /// Keep word boundaries consistent with the speech worker.
    static func tokens(_ text: String) -> [Substring] {
        text.matches(of: /[\p{L}\p{N}]+(?:['’\-][\p{L}\p{N}]+)*/).map(\.output)
    }

    /// The one contiguous range that differs.
    static func edit(_ from: [String], _ to: [String]) -> (old: Range<Int>, new: Range<Int>) {
        let prefix = zip(from, to).prefix(while: ==).count
        let suffix = zip(from.dropFirst(prefix).reversed(), to.dropFirst(prefix).reversed()).prefix(while: ==).count
        return (prefix..<(from.count - suffix), prefix..<(to.count - suffix))
    }

    /// The words a user changed: a different word, or only its case when no word differs.
    static func change(_ from: [Substring], _ to: [Substring]) -> (old: Range<Int>, new: Range<Int>) {
        let words = edit(from.map { $0.lowercased() }, to.map { $0.lowercased() })
        return words.old.isEmpty && words.new.isEmpty ? edit(from.map(String.init), to.map(String.init)) : words
    }

    /// The matcher only accepts spaces between words. Never join separate
    /// sentences, or check for a phrase somewhere else in the transcript.
    static func contiguous(_ words: ArraySlice<Substring>) -> Bool {
        zip(words, words.dropFirst()).allSatisfy { left, right in
            left.base[left.endIndex..<right.startIndex].allSatisfy { $0 == " " }
        }
    }

    /// Where `words` occurs in `text`.
    static func occurrences(of words: some Collection<String>, in text: [String]) -> [Int] {
        guard !words.isEmpty, words.count <= text.count else { return [] }
        return (0...(text.count - words.count)).filter { text[$0..<($0 + words.count)].elementsEqual(words) }
    }

    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for i in a.indices {
            var diagonal = row[0]
            row[0] = i + 1
            for j in b.indices {
                let above = row[j + 1]
                row[j + 1] = min(above + 1, row[j] + 1, diagonal + (a[i] == b[j] ? 0 : 1))
                diagonal = above
            }
        }
        return row[b.count]
    }

    /// Close enough to be one word misheard, not a rewrite.
    static func related(_ a: String, _ b: String) -> Bool {
        distance(a.lowercased(), b.lowercased()) <= max(a.count, b.count) / 2 + 1
    }

    // MARK: Raw recognition

    /// What the recognizer wrote where `text` has the changed words of `pasted`, with the unchanged
    /// words of `pasted` around it. Nil unless an output has both neighbours of the change around one
    /// to three words and fits no other place of the text as well, and no output that may cover the
    /// same place says otherwise.
    static func heard(pasted: String, edited: String, in text: String, raw outputs: [String]) -> String? {
        let span = tokens(pasted)
        let change = change(span, tokens(edited)).old
        guard !change.isEmpty else { return nil }
        // A whole recording's output starts and ends where the text does. A live window's may not.
        let whole = outputs.count == 1
        let start = "\u{2}", end = "\u{3}"
        let final = [start] + tokens(text).map { $0.lowercased() } + [end]
        let places = occurrences(of: span.map { $0.lowercased() }, in: final)
        guard places.count == 1, let place = places.first else { return nil }
        let gap = (place + change.lowerBound)..<(place + change.upperBound)
        let elsewhere = gaps(in: final, like: gap, of: final).filter { !$0.overlaps(gap) }

        var found: [String: String] = [:]
        var raws: [[String]] = []
        var placed = false
        for output in outputs {
            let words = tokens(output)
            let raw = (whole ? [start] : []) + words.map { $0.lowercased() } + (whole ? [end] : [])
            raws.append(raw)
            for candidate in gaps(in: raw, like: gap, of: final) {
                let context = shared(raw, candidate, final, gap)
                // The same neighbours can stand around another word of the text. An output that fits
                // both places can contradict a match, but is no evidence for one.
                let rival = elsewhere.map { other in
                    shared(raw, candidate, final, other) + (raw[candidate] == final[other] ? other.count : 0)
                }.max() ?? 0
                if rival > context { continue }
                if rival < context { placed = true }
                let offset = whole ? 1 : 0
                let match = words[(candidate.lowerBound - offset)..<(candidate.upperBound - offset)]
                guard contiguous(match), sameWords(Array(raw[candidate]), Array(final[gap])) else { return nil }
                let heard = match.joined(separator: " ")
                found[heard.lowercased()] = heard
            }
        }
        guard placed, found.count == 1, let (key, match) = found.first else { return nil }
        // An output can end, or differ, right beside the word. It must not contradict the match.
        let heard = tokens(key).map(String.init)
        func mirrored(_ words: [String]) -> [String] { words.reversed().map { String($0.reversed()) } }
        let after = Array(final[gap.upperBound...]), before = Array(final[..<gap.lowerBound])
        for raw in raws where contradicts(raw, before: before, heard: heard, after: after)
            || contradicts(mirrored(raw), before: mirrored(after), heard: mirrored(heard), after: mirrored(before)) { return nil }
        return pasted[..<span[change.lowerBound].startIndex] + match + pasted[span[change.upperBound - 1].endIndex...]
    }

    /// One to three words of `text` between the two words around `gap` in `final`.
    private static func gaps(in text: [String], like gap: Range<Int>, of final: [String]) -> [Range<Int>] {
        guard gap.lowerBound > 0, gap.upperBound < final.count else { return [] }
        let left = final[gap.lowerBound - 1], right = final[gap.upperBound]
        return text.indices.filter { $0 > 0 && text[$0 - 1] == left }.compactMap { lower in
            guard let upper = text[lower...].dropFirst().prefix(3).firstIndex(of: right),
                  !text[lower..<upper].contains(left) else { return nil }
            return lower..<upper
        }
    }

    /// How many words around two gaps are the same, counted outwards.
    private static func shared(_ a: [String], _ gap: Range<Int>, _ b: [String], _ other: Range<Int>) -> Int {
        zip(a[..<gap.lowerBound].reversed(), b[..<other.lowerBound].reversed()).prefix(while: ==).count
            + zip(a[gap.upperBound...], b[other.upperBound...]).prefix(while: ==).count
    }

    /// Whether `raw` reaches the word from its left and then has something other than `heard`. The
    /// words may belong to another place of the text, if they fit there better.
    private static func contradicts(_ raw: [String], before: [String], heard: [String], after: [String]) -> Bool {
        /// Words that agree. An output can stop in the middle of its last word.
        func agreeing(_ words: ArraySlice<String>, _ expected: some Collection<String>) -> Int {
            zip(words.indices, expected).prefix { index, word in
                words[index] == word || (index == raw.count - 1 && word.hasPrefix(words[index]))
            }.count
        }
        func reach(_ index: Int, _ text: some BidirectionalCollection<String>) -> Int {
            zip(raw[..<index].reversed(), text.reversed()).prefix(while: ==).count
        }
        let final = before + heard + after
        return raw.indices.contains { index in
            guard index > 0, raw[index - 1] == before.last else { return false }
            let words = raw[index...]
            guard agreeing(words, heard) < min(words.count, heard.count) else { return false }
            let here = reach(index, before)
            return !final.indices.contains { other in
                other != before.count && other > 0 && final[other - 1] == raw[index - 1]
                    && reach(index, final[..<other]) + agreeing(words, final[other...]) > here
            }
        }
    }

    /// Between two anchors, one word stands for one word. A split or merged word ("design kit",
    /// "DesignKit") must match as a whole: with a filler word beside it the span is a guess.
    private static func sameWords(_ raw: [String], _ final: [String]) -> Bool {
        if raw.count == final.count { return true }
        let target = final.joined()
        let whole = distance(raw.joined(), target)
        guard whole <= max(raw.joined().count, target.count) / 3 else { return false }
        return raw.count < final.count
            || (distance(raw.dropFirst().joined(), target) > whole && distance(raw.dropLast().joined(), target) > whole)
    }

    /// Whether a word of `text` opens a sentence or line, where a capital says nothing about the word.
    static func opensSentence(_ word: Substring) -> Bool {
        let text = word.base[..<word.startIndex]
        guard let last = text.last(where: { $0.isNewline || !($0.isWhitespace || "\"'“”‘’([{*_-–—•".contains($0)) }) else { return true }
        return last.isNewline || ".!?…:".contains(last)
    }
}
