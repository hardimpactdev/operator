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
    /// words of `pasted` around it. Nil unless the words directly before and after the change fix one
    /// place in the raw output, and every output that has that place agrees.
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
        let lower = place + change.lowerBound, upper = place + change.upperBound

        var found: [String: String] = [:]
        for output in outputs {
            let words = tokens(output)
            let raw = (whole ? [start] : []) + words.map { $0.lowercased() } + (whole ? [end] : [])
            guard let from = anchor(final, raw, at: lower, before: true),
                  let to = anchor(final, raw, at: upper, before: false) else { continue }
            guard from < to, to - from <= 3 else { return nil }
            let offset = whole ? 1 : 0
            let match = words[(from - offset)..<(to - offset)]
            guard contiguous(match), sameWords(match.map { $0.lowercased() }, Array(final[lower..<upper])) else { return nil }
            let heard = match.joined(separator: " ")
            found[heard.lowercased()] = heard
        }
        guard found.count == 1, let match = found.values.first else { return nil }
        return pasted[..<span[change.lowerBound].startIndex] + match + pasted[span[change.upperBound - 1].endIndex...]
    }

    /// The raw position beside the shortest context that occurs once in both texts.
    private static func anchor(_ final: [String], _ raw: [String], at index: Int, before: Bool) -> Int? {
        for size in 1...8 {
            let range = before ? (index - size)..<index : index..<(index + size)
            guard range.lowerBound >= 0, range.upperBound <= final.count else { return nil }
            let context = final[range]
            let matches = occurrences(of: context, in: raw)
            guard let match = matches.first else { return nil }
            if matches.count == 1, occurrences(of: context, in: final).count == 1 { return before ? match + size : match }
        }
        return nil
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
