import Foundation

// Whisper's alternatives (Settings → Post-processing → Use Whisper's alternatives): where greedy
// decoding was unsure between two tokens, the word Whisper would have written with its runner-up
// token goes to the cleanup model as a hint ("cute" or "queue"), and the guard lets the model
// pick it. Whisper's own text is unchanged: the runner-ups are read from the same decoding pass
// (Model/Transcriber.swift), and each alternative word is finished by a short greedy branch from
// the decoder's cache. Pure Swift (whisper-checks); the MLX part is in Transcriber.

/// One uncertain spot: the words Whisper wrote and what it might have written instead.
struct Alternative: Equatable {
    /// The words as transcribed ("cute"), one to three words.
    var heard: String
    /// What Whisper would have written with a runner-up token ("queue"), closest first.
    var options: [String]
    /// Log-probability of the chosen token minus the best runner-up's (nats): small = unsure.
    var gap: Double
    /// Dictionary notes of the options (Text/TermNotes.swift), for the Note line.
    var notes: [String] = []
}

enum Alternatives {
    /// A token is unsure when a runner-up text token is within this many nats of it...
    static let maxGap: Float = evaluation(0) ?? 1.5
    /// ...and has at least this probability.
    static let minProbability: Float = evaluation(1) ?? 0.1
    /// Runner-ups inspected per token.
    static let topK = 4
    /// At most this many spots per 30-second window (the closest calls), two options each.
    static let perWindow = evaluation(2).map { Int($0) } ?? 4
    static let optionsPerSpot = 2
    /// An alternative word must end within this many tokens after the runner-up token.
    static let maxContinuation = 3
    /// Longest alternative or heard phrase, in words.
    static let maxWords = 3
    /// At most this many alternatives per cleanup call (a pause part or the whole dictation).
    static let perCall = evaluation(3).map { Int($0) } ?? 4

    /// `OPERATOR_ALTERNATIVES_EVAL=<maxGap>,<minProbability>,<perWindow>,<perCall>` (measurements only):
    /// looser limits, so thresholds can be tuned offline on the offered alternatives.
    private static func evaluation(_ index: Int) -> Float? {
        guard let value = ProcessInfo.processInfo.environment["OPERATOR_ALTERNATIVES_EVAL"] else { return nil }
        let parts = value.split(separator: ",")
        return index < parts.count ? Float(parts[index]) : nil
    }

    /// One sampled token of a greedy decode: its position in the decoder's sequence, the token,
    /// its log-probability and the best few tokens (any order, the chosen one may be among them).
    struct Step {
        var position: Int
        var token: Int
        var logprob: Float
        var top: [(token: Int, logprob: Float)]
    }

    /// A runner-up token to branch from.
    struct Branch: Equatable {
        var position: Int
        var token: Int
        var gap: Float
    }

    /// Letters and digits, lowercased: "Cute," and "cute" are the same word; "4-9" and "49" too.
    static func letters(_ text: String) -> [Unicode.Scalar] {
        CleanupGuard.letters(CleanupGuard.words(text))
    }

    /// The runner-up tokens worth a branch: text tokens (`text` is nil for special and timestamp
    /// tokens) that are close to the chosen one and spell something else. The runner-up must
    /// spell letters or digits (punctuation instead of a word is a sentence choice, not a
    /// misheard word), and where the chosen token is punctuation it must continue the word
    /// ("4-9" or "429"; not "it." or "it hey"). The closest `perWindow` positions,
    /// `optionsPerSpot` runner-ups each, in sequence order.
    static func branches(_ steps: [Step], text: (Int) -> String?) -> [Branch] {
        var byPosition: [Int: [Branch]] = [:]
        for step in steps {
            guard let chosen = text(step.token) else { continue }
            let chosenLetters = letters(chosen)
            for alt in step.top where alt.token != step.token {
                let gap = step.logprob - alt.logprob
                guard gap < maxGap, alt.logprob > log(minProbability), let t = text(alt.token) else { continue }
                let altLetters = letters(t)
                guard !altLetters.isEmpty, altLetters != chosenLetters,
                      !(chosenLetters.isEmpty && startsWord(t)) else { continue }
                byPosition[step.position, default: []].append(Branch(position: step.position, token: alt.token, gap: gap))
            }
        }
        let spots = byPosition.values
            .map { Array($0.sorted { ($0.gap, $0.token) < ($1.gap, $1.token) }.prefix(optionsPerSpot)) }
            .sorted { ($0[0].gap, $0[0].position) < ($1[0].gap, $1[0].position) }
            .prefix(perWindow)
        return spots.flatMap { $0 }.sorted { ($0.position, $0.gap) < ($1.position, $1.gap) }
    }

    /// A token with this text begins a new word (Whisper's tokens carry the leading space).
    static func startsWord(_ text: String) -> Bool {
        text.unicodeScalars.first?.properties.isWhitespace ?? false
    }

    /// The word before ends where a token with this text comes: a new word, closing punctuation,
    /// or a special or timestamp token (nil). Inner "-" and "'" keep the word going ("4-9", "the maintainer's").
    static func endsWord(before text: String?) -> Bool {
        guard let first = text?.unicodeScalars.first else { return true }
        return first.properties.isWhitespace || ",.!?;:)]}\"".unicodeScalars.contains(first)
    }

    /// The tokens of the decoded sequence that an alternative at `position` replaces, or nil when
    /// the alternative is not a replacement. It starts at the word's start (when the chosen or the
    /// runner-up token continues the word before, at that word's start). It ends where the
    /// branch rejoins Whisper's sequence: `boundary` is the token that ended the branch (nil for a
    /// special or timestamp token), and it must spell the token after the chosen word (a
    /// substitution: "cute" or "queue"), or one or two words later (a merge: "sim linked" or
    /// "symlinked"). A branch that rejoins at the chosen token itself inserted a word ("Could" or
    /// "And could"), and one that never rejoins wrote something else: both are no replacement.
    /// `first` is the first sampled position.
    static func span(_ tokens: [Int], position: Int, first: Int, alternative: String, boundary: Int?,
                     text: (Int) -> String?) -> Range<Int>? {
        var start = position
        let chosenStarts = text(tokens[position]).map(startsWord) ?? true
        if !(chosenStarts && startsWord(alternative)) {
            // Back to the start of the word that the token before belongs to; not past punctuation.
            var s = position
            while s > first, let t = text(tokens[s - 1]) {
                if endsWord(before: t) && !startsWord(t) { break }
                s -= 1
                if startsWord(t) { break }
            }
            start = s
        }
        let rejoin = boundary.flatMap(text)
        func same(_ index: Int) -> Bool {
            let main = index < tokens.count ? text(tokens[index]) : nil
            guard let main, let rejoin else { return main == nil && rejoin == nil }
            return letters(main) == letters(rejoin) && startsWord(main) == startsWord(rejoin)
        }
        if start == position && same(position) { return nil }
        var end = position + 1
        for _ in 0..<3 {
            while end < tokens.count, !endsWord(before: text(tokens[end])) { end += 1 }
            if same(end) { return start..<end }
            guard end < tokens.count, let t = text(tokens[end]), startsWord(t) else { return nil }
            end += 1
        }
        return nil
    }

    /// The alternatives of one window: `options` are (span, the alternative's text, gap), in the
    /// order of `branches`. Same span: one entry with up to `optionsPerSpot` options. Dropped:
    /// options that spell the heard words (case, punctuation, "four" for "4"), empty ones,
    /// phrases over `maxWords` words, and options that only leave out or add words ("then can"
    /// or "can": the guard already allows small deletions, and an added word is no replacement).
    static func collect(heard: (Range<Int>) -> String, options: [(span: Range<Int>, text: String, gap: Float)]) -> [Alternative] {
        var out: [(Range<Int>, Alternative)] = []
        for option in options {
            let h = heard(option.span).trimmingCharacters(in: .whitespacesAndNewlines)
            let o = option.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let lh = letters(h), lo = letters(o)
            let wh = CleanupGuard.words(h).map(CleanupGuard.key), wo = CleanupGuard.words(o).map(CleanupGuard.key)
            guard !lh.isEmpty, !lo.isEmpty, lh != lo, wh.count <= maxWords, wo.count <= maxWords,
                  !isSubsequence(wo, of: wh), !isSubsequence(wh, of: wo) else { continue }
            if let i = out.firstIndex(where: { $0.0 == option.span }) {
                guard out[i].1.options.count < optionsPerSpot, !out[i].1.options.contains(where: { letters($0) == lo }) else { continue }
                out[i].1.options.append(o)
                out[i].1.gap = min(out[i].1.gap, Double(option.gap))
            } else {
                out.append((option.span, Alternative(heard: h, options: [o], gap: Double(option.gap))))
            }
        }
        return out.sorted { $0.0.lowerBound < $1.0.lowerBound }.map(\.1)
    }

    /// Whether `a` is `b` with words left out (a strict subsequence).
    static func isSubsequence(_ a: [String], of b: [String]) -> Bool {
        guard a.count < b.count else { return false }
        var i = 0
        for word in b where i < a.count && word == a[i] { i += 1 }
        return i == a.count
    }

    /// The alternatives whose heard words occur in `text` (the transcript the model gets: filler
    /// rules and output filters may have removed some), the closest calls first, at most
    /// `perCall`, in text order.
    /// Heard words that spell a reference term (`terms`: dictionary and screen words) are kept as
    /// they are: the dictionary decides names ("Laya", not Whisper's runner-up "Laia").
    static func present(_ alternatives: [Alternative], in text: String, terms: [String] = []) -> [Alternative] {
        let words = CleanupGuard.words(text).map(CleanupGuard.key)
        let termLetters = Set(terms.flatMap { term -> [[Unicode.Scalar]] in
            let parts = CleanupGuard.words(term)
            return [CleanupGuard.letters(parts)] + parts.map { CleanupGuard.letters([$0]) }
        })
        var seen = Set<String>()
        let found = alternatives.filter { alt in
            guard !termLetters.contains(letters(alt.heard)) else { return false }
            let w = CleanupGuard.words(alt.heard).map(CleanupGuard.key)
            guard !w.isEmpty, words.count >= w.count,
                  (0...(words.count - w.count)).contains(where: { Array(words[$0..<($0 + w.count)]) == w }) else { return false }
            return seen.insert(w.joined(separator: " ") + "\t" + alt.options.joined(separator: "\t")).inserted
        }
        let kept = found.enumerated().sorted { ($0.element.gap, $0.offset) < ($1.element.gap, $1.offset) }.prefix(perCall)
        return kept.sorted { $0.offset < $1.offset }.map(\.element)
    }

    /// `text` with each alternative's first (or `index`th) option in place of its heard words,
    /// for drafting the model's reply (speculative decoding).
    static func substituted(_ text: String, _ alternatives: [Alternative], option index: Int = 0) -> String {
        var s = text
        for alt in alternatives where index < alt.options.count {
            if let r = s.range(of: alt.heard) { s.replaceSubrange(r, with: alt.options[index]) }
        }
        return s
    }
}
