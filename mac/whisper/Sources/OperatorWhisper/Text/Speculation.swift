import Foundation

// Lossless speculative decoding for post-processing (prompt lookup). The cleanup model's reply is
// mostly a copy of the transcript, so the next tokens are guessed from the transcript where the
// reply's last tokens occur in it (the draft), and the model checks the whole draft in one
// forward pass. A drafted token is kept only when it equals the model's greedy choice at its
// position, and the pass also yields the model's own next token, so the reply is exactly the one
// greedy decoding gives, token for token. Pure Swift: the model is behind `DraftModel`, so the
// loop is tested with a fake one (whisper-checks); LM/Cleaner.swift runs it on MLX.

/// A model with a cache that `SpeculativeGreedy` can run windows through.
protocol DraftModel: AnyObject {
    /// Runs `tokens` (the last chosen token, then a draft) through the model, extending its
    /// cache, and returns the greedy choice after each of them (as many as `tokens`).
    func verify(_ tokens: [Int]) -> [Int]
    /// Keeps the first `kept` of the `count` tokens the last `verify` added to the cache.
    func keep(_ kept: Int, of count: Int)
    /// The most tokens the next `verify` may take (at least 1).
    func windowLimit() -> Int
}

/// MLX 0.32.2's vector attention handles at most eight queries, with at
/// most 32 query/head pairs per KV head. Wider heads require serial attention.
enum VerificationWindow {
    static func queries(headDim: Int, gqa: Int) -> Int {
        headDim > 256 ? 1 : max(1, min(8, 32 / gqa))
    }
}

/// Guesses the reply's next tokens from the tokens it is likely to copy.
struct PromptLookup {
    /// Searched in order; the first is the transcript (followed by the end-of-turn token), the
    /// others add the reference terms and earlier text.
    let sources: [[Int]]
    /// Draft length by how the draft was found: index 0 when nothing matched (continue where the
    /// last match ended), else the number of reply tokens matched (1...3). A longer match is
    /// more often copied on; a draft token costs part of a step, so weak guesses stay short.
    /// Measured on real dictations (Mac mini M4, Qwen3.5 2B): the fallback's first token was wrong in
    /// 95% of passes, one-token matches kept 60% of their tokens, three-token matches 88%.
    var lengths: [Int]
    /// Where in the transcript the reply continues: after the last match.
    private(set) var cursor = 0
    /// How the last draft was found: the index into `lengths`, negative for a later source.
    private(set) var lastMatch = 0

    static let defaultLengths = [1, 3, 4, 8]

    // Include the already chosen token to fill 8-, 12- or 16-row windows.
    // The smaller Gemma benefits from a longer initial copy attempt.
    static func gemmaLengths(gqa: Int) -> [Int] {
        gqa == 8 ? [1, 11, 7, 15] : [1, 7, 7, 11]
    }

    init(sources: [[Int]], lengths: [Int] = PromptLookup.defaultLengths) {
        self.sources = sources
        self.lengths = lengths
    }

    /// Up to `count` tokens that may follow `reply`.
    mutating func draft(after reply: [Int], count: Int) -> [Int] {
        guard count > 0 else { return [] }
        for n in stride(from: min(lengths.count - 1, reply.count), through: 1, by: -1) {
            let suffix = Array(reply.suffix(n))
            for (index, source) in sources.enumerated() {
                guard let at = match(suffix, in: source, near: index == 0 ? cursor : 0) else { continue }
                if index == 0 { cursor = at }
                lastMatch = index == 0 ? n : -n
                return Array(source[at..<min(at + min(count, lengths[n]), source.count)])
            }
        }
        // Nothing matches (the reply added or changed a word): continue where the last match ended.
        lastMatch = 0
        let source = sources.first ?? []
        return cursor < source.count ? Array(source[cursor..<min(cursor + min(count, lengths[0]), source.count)]) : []
    }

    /// The position after an occurrence of `suffix` that has tokens after it: the first at or
    /// after `near`, else the last before it.
    private func match(_ suffix: [Int], in source: [Int], near: Int) -> Int? {
        let n = suffix.count
        guard source.count > n else { return nil }
        var before: Int?
        for start in 0..<(source.count - n) where source[start] == suffix[0] && Array(source[start..<(start + n)]) == suffix {
            if start + n >= near { return start + n }
            before = start + n
        }
        return before
    }
}

enum SpeculativeGreedy {
    struct Result {
        var tokens: [Int]
        var timedOut: Bool
        /// Forward passes after the prompt, and tokens drafted and accepted (for tuning).
        var passes = 0
        var drafted = 0
        var accepted = 0
        /// Per pass: how the draft was found (`PromptLookup.lastMatch`), its length, tokens kept.
        var trace: [(match: Int, drafted: Int, accepted: Int)] = []
    }

    /// Greedy decoding from `first` (the prompt's greedy token) until a `stop` token (not
    /// included) or `limit` tokens, like one-token steps: `now() > deadline` after a pass ends it
    /// with `timedOut`. `lookup` drafts the tokens.
    static func run(first: Int, model: DraftModel, lookup: inout PromptLookup, stop: Set<Int>, limit: Int,
                    deadline: TimeInterval, now: () -> TimeInterval) -> Result {
        var result = Result(tokens: [], timedOut: false)
        var next = first
        while true {
            if stop.contains(next) { return result }
            result.tokens.append(next)
            if result.tokens.count >= limit { return result }
            if now() > deadline || CleanupInterrupt.check?() == true { result.timedOut = true; return result }
            // Drafted tokens past the limit could never be used.
            let room = min(model.windowLimit() - 1, limit - result.tokens.count)
            let guess = lookup.draft(after: result.tokens, count: room)
            let window = [next] + guess
            let choices = model.verify(window)
            precondition(choices.count == window.count, "verify must return one choice per token")
            result.passes += 1
            result.drafted += guess.count
            var kept = 0
            while kept < guess.count && guess[kept] == choices[kept] { kept += 1 }
            result.accepted += kept
            result.trace.append((guess.isEmpty ? 9 : lookup.lastMatch, guess.count, kept))
            for token in guess.prefix(kept) {
                if stop.contains(token) { return result }
                result.tokens.append(token)
                if result.tokens.count >= limit { return result }
            }
            if kept < guess.count { model.keep(kept + 1, of: window.count) }
            next = choices[kept]
        }
    }
}

/// A verified input is safe to retain only if the previous greedy choice
/// selected it. A guarded row must be recomputed, including its KV entries.
enum PreviousPass {
    struct Prefix: Equatable {
        let kept: Int
        let next: Int?
    }

    static func prefix(inputs: [Int], choices: [Int], margins: [Float], eos: Int) -> Prefix {
        for i in inputs.indices {
            guard margins[i] >= 0.5 else { return Prefix(kept: i, next: nil) }
            let next = choices[i]
            if next == eos || i + 1 == inputs.count || next != inputs[i + 1] {
                return Prefix(kept: i + 1, next: next)
            }
        }
        return Prefix(kept: 0, next: nil)
    }
}

/// Tail preparation (Text/SentenceWindow.swift, `TailPrep`): a disposable cleanup call ends between
/// passes when the stop or other work arrives, like a call past its deadline. Work queue only.
enum CleanupInterrupt {
    nonisolated(unsafe) static var check: (() -> Bool)?
}
