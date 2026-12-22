import Foundation

/// Beam search at temperature 0, ported from OpenAI Whisper's `BeamSearchDecoder` (patience,
/// finished-sequence handling, `finalize`) and `MaximumLikelihoodRanker` with
/// `length_penalty=None` (mlx-audio's Python decoder, which the model code follows, has none).
///
/// The model side is two closures, so the search itself is testable without MLX:
/// `logprobs(sequences)` returns, for every live beam, the log-probabilities of the next token
/// after the logit filters (the first call sees the initial tokens, later calls one new token
/// per beam), and `rearrange(sources)` reorders the model's key/value cache so that beam `i`
/// continues from beam `sources[i]`.
enum BeamSearch {
    struct Result {
        /// Sampled tokens without the initial tokens and without the end token.
        var tokens: [Int]
        var sumLogprob: Float
        var avgLogprob: Double { Double(sumLogprob) / Double(tokens.count + 1) }
    }

    /// Indices of the `k` largest values, largest first (ties: lower index first).
    static func top(_ row: [Float], _ k: Int) -> [Int] {
        var best: [Int] = []
        best.reserveCapacity(k + 1)
        for i in row.indices {
            let v = row[i]
            if best.count == k, let last = best.last, !(v > row[last]) { continue }
            var at = best.count
            while at > 0, v > row[best[at - 1]] { at -= 1 }
            best.insert(i, at: at)
            if best.count > k { best.removeLast() }
        }
        return best
    }

    static func decode(
        initial: [Int], beamSize: Int, patience: Double = 1.0, eot: Int, maxSteps: Int, maxLength: Int,
        logprobs: (_ sequences: [[Int]]) throws -> [[Float]], rearrange: (_ sources: [Int]) -> Void
    ) rethrows -> Result {
        let maxCandidates = Int((Double(beamSize) * patience).rounded(.toNearestOrEven))
        var sequences = [[Int]](repeating: initial, count: beamSize)
        var sums = [Float](repeating: 0, count: beamSize)
        // Insertion-ordered like Python dicts.
        var finished: [[Int]] = []
        var finishedScore: [[Int]: Float] = [:]

        for _ in 0..<maxSteps {
            let rows = try logprobs(sequences)
            // STEP 1: cumulative log-probabilities of every candidate. The beams start out
            // identical, so the same sequence can come from several beams: the last one wins,
            // at the position of the first (Python dict assignment).
            var order: [[Int]] = []
            var scores: [[Int]: Float] = [:]
            var sources: [[Int]: Int] = [:]
            for j in 0..<beamSize {
                for token in top(rows[j], beamSize + 1) {
                    let sequence = sequences[j] + [token]
                    if scores[sequence] == nil { order.append(sequence) }
                    scores[sequence] = sums[j] + rows[j][token]
                    sources[sequence] = j
                }
            }
            // STEP 2: keep the best beamSize unfinished candidates (stable sort, like Python).
            let ranked = order.enumerated().sorted { a, b in
                let sa = scores[a.element]!, sb = scores[b.element]!
                return sa != sb ? sa > sb : a.offset < b.offset
            }.map(\.element)
            var next: [[Int]] = []
            var nextSources: [Int] = []
            var newlyFinished: [[Int]] = []
            for sequence in ranked {
                if sequence.last == eot {
                    newlyFinished.append(sequence)
                } else {
                    sums[next.count] = scores[sequence]!
                    next.append(sequence)
                    nextSources.append(sources[sequence]!)
                    if next.count == beamSize { break }
                }
            }
            rearrange(nextSources)
            sequences = next
            // Newly finished sequences, best first, until the candidate list is full.
            for sequence in newlyFinished {
                if finished.count >= maxCandidates { break }
                if finishedScore[sequence] == nil { finished.append(sequence) }
                finishedScore[sequence] = scores[sequence]!
            }
            if finished.count >= maxCandidates || sequences[0].count > maxLength { break }
        }

        // finalize: not enough finished sequences, so add the live beams, best first.
        if finished.count < beamSize {
            let byScore = sums.indices.sorted { sums[$0] != sums[$1] ? sums[$0] > sums[$1] : $0 > $1 }
            for j in byScore {
                let sequence = sequences[j] + [eot]
                if finishedScore[sequence] == nil { finished.append(sequence) }
                finishedScore[sequence] = sums[j]
                if finished.count >= beamSize { break }
            }
        }

        // MaximumLikelihoodRanker, length_penalty None: sum log-probability / length.
        var best: Result?
        var bestScore = -Double.infinity
        for sequence in finished {
            var tokens = Array(sequence[initial.count...])
            if let end = tokens.firstIndex(of: eot) { tokens = Array(tokens[..<end]) }
            let sum = finishedScore[sequence]!
            let score = Double(sum) / Double(tokens.count)
            if best == nil || score > bestScore {
                best = Result(tokens: tokens, sumLogprob: sum)
                bestScore = score
            }
        }
        return best!
    }
}
