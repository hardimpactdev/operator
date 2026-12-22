import Foundation

/// Qwen's Dictionary decisions, or Operator Dev's Sentence rewrite, on the Operator server, with the
/// local Cleaner as fallback: the same prompts as ids (LM/PromptTokens.swift), the same constrained
/// digits and threshold, the same greedy rewrite. `local` returns the local Cleaner, loading it
/// when Settings freed it; `record` notes which side answered.
final class ServerCleaner: CleanupModel {
    let prompt: PromptTokens
    private let client: ServerClient
    private let local: () -> (any LocalCleaner)?
    private let record: (_ server: Bool, _ failure: String?) -> Void
    /// The server's decision model (nil: its default), and the last answer's probabilities (measurements).
    var model: String?
    private(set) var lastProbabilities: [[Double]] = []
    /// The last rewrite's GPU seconds and reply tokens (measurements).
    var lastRewrite: (seconds: Double, tokens: Int)?

    init(prompt: PromptTokens, client: ServerClient, local: @escaping () -> (any LocalCleaner)?, record: @escaping (Bool, String?) -> Void) {
        self.prompt = prompt
        self.client = client
        self.local = local
        self.record = record
    }

    /// Speculative rewrites on the server; `OPERATOR_SERVER_DRAFTS=off` for measurements.
    static let drafts = ProcessInfo.processInfo.environment["OPERATOR_SERVER_DRAFTS"] != "off"

    var answersWithEdits: Bool { Cleaner.editsDefault }
    var filtersProfanity: Bool { prompt.filtersProfanity }

    /// The dictation's reference line on the server while the user still talks (Worker.prepareCleanup).
    func prepare(_ reference: String) {
        guard !answersWithEdits else { return }
        client.prefill(prefix: prompt.rewritePrefix(reference), tokens: prompt.special, model: model)
    }
    var decides: Bool { answersWithEdits && prompt.digits.count == 10 }
    var decidesVariants: Bool { !answersWithEdits && Cleaner.decisionsDefault && prompt.digits.count == 10 }

    /// The rewrite on the server (its edit-list prompt, a measurement, stays local).
    func complete(_ text: String, reference: String, before: String, alternatives: [Alternative], deadline: TimeInterval) -> String? {
        guard !answersWithEdits else {
            return local()?.complete(text, reference: reference, before: before, alternatives: alternatives, deadline: deadline)
        }
        let call = prompt.rewrite(text, reference: reference, before: before, alternatives: alternatives)
        let tokenizer = prompt.tokenizer
        let textTokens = tokenizer.encode(text)
        // Cleaner.complete's cap: it stops a repetition loop.
        let limit = textTokens.count * 2 + 32
        // What the reply copies, as Cleaner.complete drafts it: the transcript and its end of turn
        // first, then the reference terms and the earlier parts.
        let drafts = ServerCleaner.drafts
            ? [textTokens + [tokenizer.turnEnd], tokenizer.encode(reference), tokenizer.encode(before)].filter { !$0.isEmpty } : []
        switch client.rewrite(prefix: call.prefix, tokens: prompt.special, input: call.input, limit: limit,
                              stop: [tokenizer.turnEnd, tokenizer.endOfText], drafts: drafts, model: model) {
        case .success(let answer):
            record(true, nil)
            lastRewrite = (answer.seconds, answer.tokens.count)
            let reply = tokenizer.decode(answer.tokens)
            ReviewTrace.record("qwenRewrite", ["model": model ?? "server default", "revision": NSNull(), "location": "server",
                "input": text, "output": reply, "reference": reference, "before": before,
                "promptTokens": call.prefix + call.input, "outputTokens": answer.tokens])
            return reply
        case .failure(let failure):
            record(false, "rewrite: \(failure)")
            ReviewTrace.record("qwenRewrite", status: "failed", ["model": model ?? "server default", "revision": NSNull(),
                "location": "server", "input": text, "reference": reference, "before": before,
                "promptTokens": call.prefix + call.input, "reason": "Remote call failed; local fallback follows"])
            return local()?.complete(text, reference: reference, before: before, alternatives: alternatives, deadline: deadline)
        }
    }

    func decide(_ text: String, proposals: [Proposal], app: DecisionApp?, before: String) -> [Int]? {
        guard decides || decidesVariants, !proposals.isEmpty else { return nil }
        let call = prompt.decision(text, proposals: proposals, app: app, before: before)
        switch client.decide(prefix: prompt.decisionPrefix, tokens: prompt.special, input: call.input, items: call.items,
                             threshold: Cleaner.threshold, model: model) {
        case .success(let answer):
            record(true, nil)
            lastProbabilities = answer.probabilities
            ReviewTrace.record("qwenDecisions", ["model": model ?? "server default", "revision": NSNull(), "location": "server",
                "input": text, "before": before, "promptTokens": prompt.decisionPrefix + call.input,
                "forcedTokens": call.items.map(\.forced), "allowedTokens": call.items.map(\.allowed),
                "serverChoices": answer.choices, "probabilities": answer.probabilities,
                "outputMeaning": "constrained decision choices, not rewritten text"])
            return DecisionSelection.server(proposals: proposals, choices: answer.choices, probabilities: answer.probabilities)
        case .failure(let failure):
            record(false, "decide: \(failure)")
            ReviewTrace.record("qwenDecisions", status: "failed", ["location": "server", "input": text,
                "promptTokens": prompt.decisionPrefix + call.input, "reason": "Remote call failed; local fallback follows"])
            return local()?.decide(text, proposals: proposals, app: app, before: before)
        }
    }
}
