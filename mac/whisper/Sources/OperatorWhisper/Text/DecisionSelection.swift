import Foundation

/// The local and server cleaners' decision boundaries. Both apply each proposal's threshold;
/// a server choice alone cannot prove the higher probability needed to undo a default.
enum DecisionSelection {
    static func local(logits: [Float], proposal: Proposal) -> (choice: Int, probabilities: [Double]) {
        let top = logits.max() ?? 0
        let weights = logits.map { exp(Double($0 - top)) }
        let sum = weights.reduce(0, +)
        let probabilities = weights.map { $0 / sum }
        return (TermDecision.choose(probabilities, threshold: TermDecision.threshold(proposal)), probabilities)
    }

    static func server(proposals: [Proposal], choices: [Int], probabilities: [[Double]]) -> [Int]? {
        guard choices.count == proposals.count else { return nil }
        return proposals.enumerated().map { i, proposal in
            guard proposal.replaced != nil || proposal.variant else { return choices[i] }
            guard i < probabilities.count, probabilities[i].count == proposal.options.count + 1 else { return 0 }
            return TermDecision.choose(probabilities[i], threshold: TermDecision.threshold(proposal))
        }
    }
}
