import Foundation
import MLX

/// The cleanup model on MLX: greedy decoding of CleanupPrompt's prompt with a cached prefix.
/// The fixed prefix (system prompt and examples) is prefilled at load; a dictation's
/// "Reference:" line reused only while the complete reference matches. Runs on the worker's
/// queue only (MLX is not used from two threads).
final class Cleaner: CleanupModel {
    struct Choice {
        let key: String
        let name: String
        let repo: ModelRepo
    }

    /// Settings → Post-processing: the cleanup models of the bundled model list
    /// (whisper/Resources/models.json, pinned revisions). Only the files the cleaner reads are listed.
    static func choices() throws -> [Choice] {
        try ModelManifest.standard().models.filter { $0.role == "cleanup" }.map { Choice(key: $0.key, name: $0.name, repo: $0) }
    }

    static func choice(_ key: Any?) throws -> Choice? {
        let wanted = requested(key)
        return try choices().first { $0.key == wanted }
    }

    /// A request's cleanup model key. S1-mini was removed; a request
    /// that still names it gets Qwen3.5 4B, and results name the model that ran.
    static func requested(_ key: Any?) -> String? {
        guard let key = key as? String else { return nil }
        if key == "s1-mini" { return "qwen35-4b" }
        return key
    }

    let choice: Choice
    let loadedRevision: String
    let model: any CleanupLM
    let prompt: PromptTokens
    var tokenizer: any CleanupTokenizer { prompt.tokenizer }
    private let stop: Set<Int>
    private var fixed: [LayerCache] = []
    /// Operator Dev's layout pass (Text/Layout.swift): its own fixed prefix, prefilled at load with
    /// the rewrite prompt, for the fallback when the Operator server cannot lay out.
    private var layoutFixed: [LayerCache]?
    private var dictation: (reference: String, cache: [LayerCache])?
    /// Speculative decoding (Text/Speculation.swift); off when the self-check at load finds that
    /// verifying a window differs from one-token steps on this Mac, or for comparisons.
    var speculative = true
    /// Draft lengths (`PromptLookup.lengths`).
    var draftLengths: [Int]
    let defaultDraftLengths: [Int]
    /// The last call, for logs and tests: prompt and reply tokens, seconds, forward passes after
    /// the prompt, drafted and accepted tokens.
    private(set) var last = Stats()
    struct Stats {
        var promptTokens = 0
        var newTokens = 0
        var seconds = 0.0
        var passes = 0
        var drafted = 0
        var accepted = 0
        var trace: [[Int]] = []
        /// Seconds until the reply's first token (reference line and prompt prefilled).
        var prefillSeconds = 0.0
    }

    /// The model answers with edits (Text/EditMap.swift), not the rewritten text. Operator Dev's
    /// Sentence rewrite (`loadCleanup` with `rewrite: true`, `useRewrite`) and `OPERATOR_QWEN_EDITS=off`
    /// (measurements, wins) choose the rewrite prompt (Text/CleanupPrompt.swift) instead.
    static private(set) var editsDefault = ProcessInfo.processInfo.environment["OPERATOR_QWEN_EDITS"] != "off"

    /// Operator Dev: Qwen rewrites each sentence, so it also fixes misheard words the
    /// Dictionary never proposes ("the maine branch"). True when the mode changed: the fixed prefix
    /// differs, so a loaded cleaner must be rebuilt.
    static func useRewrite(_ on: Bool) -> Bool {
        guard ProcessInfo.processInfo.environment["OPERATOR_QWEN_EDITS"] == nil, editsDefault == on else { return false }
        editsDefault = !on
        return true
    }
    static private(set) var profanityFilterDefault = false
    static func useProfanityFilter(_ on: Bool) -> Bool {
        let changed = profanityFilterDefault != on
        profanityFilterDefault = on
        return changed
    }
    var filtersProfanity: Bool { prompt.filtersProfanity }
    let answersWithEdits: Bool
    /// Qwen decides Dictionary proposals (Text/TermDecision.swift). `OPERATOR_DECISIONS=off`
    /// restores the edit lists (measurements).
    static let decisionsDefault = ProcessInfo.processInfo.environment["OPERATOR_DECISIONS"] != "off"
    private(set) var decides = false
    /// Sentence rewrite: Qwen decides sounds-like variants first (PostProcessor.run), from its own
    /// copy of the decision prefix.
    private(set) var decidesVariants = false
    private var decisionFixed: [LayerCache]?
    /// The digit tokens "0"…"9" (decisions' answers).
    private var digits: [Int] = []
    /// The last decision's probabilities of each item's options (among the allowed digits), for measurements.
    private(set) var lastProbabilities: [[Double]] = []
    /// A term is chosen when its probability among the item's options is at least this (the
    /// likeliest term; else the heard words stay). `OPERATOR_DECISION_THRESHOLD=<p>` for measurements.
    static var threshold: Double { DecisionPrompt.threshold }

    /// `prompt`: the worker's PromptTokens for this model, when it has one (reading the 20 MB
    /// tokenizer.json once instead of twice); used only when its profanity mode is the current one.
    init(choice: Choice, directory: URL, prompt shared: PromptTokens? = nil) throws {
        loadedRevision = directory.lastPathComponent
        self.choice = choice
        if let shared, shared.filtersProfanity == Cleaner.profanityFilterDefault {
            prompt = shared
        } else {
            prompt = try PromptTokens(directory: directory, profanityFilter: Cleaner.profanityFilterDefault)
        }
        model = PromptTokens.isGemma4(directory: directory)
            ? try Gemma4Model.load(directory: directory)
            : try QwenModel.load(directory: directory)
        if let gemma = model as? Gemma4Model {
            defaultDraftLengths = PromptLookup.gemmaLengths(gqa: gemma.config.heads / gemma.config.kvHeads)
        } else {
            defaultDraftLengths = PromptLookup.defaultLengths
        }
        draftLengths = defaultDraftLengths
        stop = [prompt.tokenizer.turnEnd, prompt.tokenizer.endOfText]
        fixed = model.makeCache()
        answersWithEdits = Cleaner.editsDefault
        digits = prompt.digits
        decides = answersWithEdits && Cleaner.decisionsDefault && digits.count == 10
        prefill(tokens(decides ? DecisionPrompt.fixedPrefix() : answersWithEdits ? EditPrompt.fixedPrefix() : CleanupPrompt.fixedPrefix(profanityFilter: filtersProfanity), includeBOS: true), into: fixed)
        if decides { decisionFixed = fixed }
        decidesVariants = !answersWithEdits && Cleaner.decisionsDefault && digits.count == 10
        // Warm up: Metal builds its pipelines (and the Gated DeltaNet kernel) on first use.
        if decisionFixed != nil {
            for sample in ["We use quen for the cleanup.", "Ask Tory about the build."] {
                let proposals = TermDecision.proposals(sample, index: TermShortlist.index(["Qwen", "Tauri"]), termFix: nil, isCommon: { _ in false })
                _ = decide(sample, proposals: proposals, app: nil, before: "")
            }
        }
        // Decisions never generate text: PostProcessor.runEdits answers through `decide`, there is no
        // layout prefix in this mode, and switching to the rewrite rebuilds the cleaner. The rewrite's
        // warm-ups and speculation self-check have nothing to prepare then (speculation stays off).
        guard !decides else {
            speculative = false
            return
        }
        _ = complete("this is a warm up for the model", reference: "", before: "", alternatives: [], deadline: .infinity)
        _ = complete("thanks this is the second warm up", reference: "", before: "", alternatives: [], deadline: .infinity)
        dictation = nil
        speculative = verifiesExactly()
        if !speculative {
            try? FileHandle.standardError.write(contentsOf: Data(
                "operator-stt: speculative decoding is off: a verified window differs from one-token steps\n".utf8))
        }
    }

    /// Self-check: one-token steps and speculative windows (with a rollback inside the window,
    /// and a window longer than one attention call) must give bit-identical logits.
    func verifiesExactly() -> Bool {
        let input = tokens(CleanupPrompt.part("um we use quen in the towery app", before: ""))
        var reply = tokenizer.encode("We use Qwen in the Tauri app, and it works well for us.")
        // After rolling back to two, cover the largest production window.
        let needed = 3 + (defaultDraftLengths.max() ?? 0)
        if reply.count < needed { reply += Array(reply.prefix(needed - reply.count)) }
        let steps = fixed.map { $0.copy() }
        prefill(input, into: steps)
        var expected: [MLXArray] = []
        for token in reply {
            let logits = model(MLXArray([Int32(token)]).reshaped(1, 1), cache: steps)
            eval(logits)
            expected.append(logits[0])
        }
        let windows = QwenDraftModel(model: model, cache: fixed.map { $0.copy() })
        prefill(input, into: windows.cache)
        // Five positions, keep two; then the rest in one window.
        let first = windows.verifyLogits(Array(reply[0..<5]))
        guard (0..<5).allSatisfy({ arrayEqual(first[$0], expected[$0]).item(Bool.self) }) else { return false }
        windows.keep(2, of: 5)
        let rest = windows.verifyLogits(Array(reply[2...]))
        guard rest.dim(0) == expected.count - 2 else { return false }
        return (0..<rest.dim(0)).allSatisfy { arrayEqual(rest[$0], expected[$0 + 2]).item(Bool.self) }
    }

    private func tokens(_ pieces: [CleanupPrompt.Piece], includeBOS: Bool = false) -> [Int] { prompt.tokens(pieces, includeBOS: includeBOS) }

    @discardableResult
    private func prefill(_ ids: [Int], into cache: [LayerCache]) -> MLXArray {
        let logits = model(MLXArray(ids.map(Int32.init)).reshaped(1, -1), cache: cache)
        eval([logits] + cache.flatMap(\.arrays))
        return logits
    }

    /// The prefix cache for this reference line: the fixed prefix plus the line.
    private func base(_ reference: String) -> [LayerCache] {
        if reference.isEmpty { return fixed }
        if let dictation, dictation.reference == reference { return dictation.cache }
        let cache = fixed.map { $0.copy() }
        prefill(tokenizer.encode(reference), into: cache)
        dictation = (reference, cache)
        return cache
    }

    func complete(_ text: String, reference: String, before: String, alternatives: [Alternative], deadline: TimeInterval) -> String? {
        let (reply, refPrefix, input) = completeUntraced(text, reference: reference, before: before, alternatives: alternatives, deadline: deadline)
        // The trace's prompt is the one just prefilled: the rewrite's fixed prefix and reference
        // line, then this call's input (prompt.rewrite's tokens, without building them again).
        guard ReviewTrace.isRecording else { return reply }
        ReviewTrace.record(answersWithEdits ? "qwenEdits" : "qwenRewrite", status: reply == nil ? "failed" : "completed", [
            "model": choice.key, "revision": loadedRevision, "location": "local",
            "input": text, "output": reply as Any? ?? NSNull(), "reference": reference, "before": before,
            "promptTokens": answersWithEdits ? [] : prompt.rewritePrefix(refPrefix) + input,
            "promptAvailability": answersWithEdits ? "unavailable for experimental edits mode" : "exact tokens",
        ])
        return reply
    }

    private func completeUntraced(_ text: String, reference: String, before: String, alternatives: [Alternative],
                                  deadline: TimeInterval) -> (reply: String?, refPrefix: String, input: [Int]) {
        let started = ProcessInfo.processInfo.systemUptime
        // Edits: `reference` is the sentence's shortlist line, part of this call's prompt (no
        // per-dictation reference; the fixed prefix only). Rewrite: keep any trailing `Language:`
        // line in `input` so `base(refPrefix)` stays hot across `prepareCleanup` and code-switching.
        let (refPrefix, langLine) = answersWithEdits ? ("", "") : ProfanityFilter.splitReference(reference)
        let cache = (answersWithEdits ? fixed : base(refPrefix)).map { $0.copy() }
        let partTokens = tokens(answersWithEdits ? EditPrompt.part(text, terms: reference)
                                                 : CleanupPrompt.part(text, before: before, alternatives: alternatives))
        let input = (langLine.isEmpty ? [] : tokenizer.encode(langLine)) + partTokens
        let textTokens = tokenizer.encode(text)
        // No time limit (PostProcessor.timeout): this cap is what stops a repetition loop.
        let limit = textTokens.count * 2 + 32
        // The transcript first (the reply copies it and then ends its turn), then the reference
        // terms and the earlier parts; with Whisper's alternatives, the transcript with them in
        // place (a reply that takes one continues from there).
        let swapped = alternatives.isEmpty ? [] : (0..<Alternatives.optionsPerSpot).map {
            tokenizer.encode(Alternatives.substituted(text, alternatives, option: $0)) + [tokenizer.turnEnd]
        }
        let sources = [textTokens + [tokenizer.turnEnd], tokenizer.encode(refPrefix), tokenizer.encode(before)].filter { !$0.isEmpty } + swapped
        let reply = generate(cache, input: input, sources: sources, limit: limit, deadline: deadline, started: started).map { tokenizer.decode($0) }
        return (reply, refPrefix, input)
    }

    func prepareLayout() {
        guard !answersWithEdits, layoutFixed == nil else { return }
        let cache = model.makeCache()
        prefill(tokens(LayoutPrompt.fixedPrefix(), includeBOS: true), into: cache)
        layoutFixed = cache
    }

    /// Operator Dev's layout pass on this Mac (Server/LayoutPass.swift falls back to it): the layout
    /// prompt's user turn `input` after its own prefix, drafting from `copy` (the open block and
    /// the new sentences, which the reply mostly copies). Nil without that prefix (not the
    /// rewrite mode).
    func layout(_ input: [Int], copy: [Int], limit: Int) -> String? {
        prepareLayout()
        guard let layoutFixed else { return nil }
        let started = ProcessInfo.processInfo.systemUptime
        return generate(layoutFixed.map { $0.copy() }, input: input, sources: [copy + [tokenizer.turnEnd]], limit: limit,
                        deadline: .infinity, started: started).map { tokenizer.decode($0) }
    }

    /// Greedy tokens after `input` in `cache` until a stop token, `limit` tokens, or `deadline`
    /// (then nil); speculative with drafts from `sources` (Text/Speculation.swift).
    private func generate(_ cache: [LayerCache], input: [Int], sources: [[Int]], limit: Int, deadline: TimeInterval,
                          started: TimeInterval) -> [Int]? {
        // Ended before it began: not even the prompt's pass.
        if CleanupInterrupt.check?() == true { return nil }
        var y = argMax(prefill(input, into: cache), axis: -1)
        var out: [Int] = []
        var timedOut = false
        var stats = Stats(promptTokens: input.count)
        stats.prefillSeconds = ProcessInfo.processInfo.systemUptime - started
        if speculative {
            var lookup = PromptLookup(sources: sources, lengths: draftLengths)
            let result = SpeculativeGreedy.run(
                first: y.item(Int.self), model: QwenDraftModel(model: model, cache: cache), lookup: &lookup, stop: stop,
                limit: limit, deadline: deadline, now: { ProcessInfo.processInfo.systemUptime })
            out = result.tokens
            timedOut = result.timedOut
            stats.passes = result.passes; stats.drafted = result.drafted; stats.accepted = result.accepted
            stats.trace = result.trace.map { [$0.match, $0.drafted, $0.accepted] }
        } else {
            while true {
                // Queue the next step before reading this token (as mlx-lm's generate does).
                let next = argMax(model(y.reshaped(1, 1), cache: cache), axis: -1)
                asyncEval(next)
                stats.passes += 1
                let token = y.item(Int.self)
                if stop.contains(token) { break }
                out.append(token)
                if out.count >= limit { break }
                if ProcessInfo.processInfo.systemUptime > deadline || CleanupInterrupt.check?() == true { timedOut = true; break }
                y = next
            }
        }
        stats.newTokens = out.count
        stats.seconds = ProcessInfo.processInfo.systemUptime - started
        last = stats
        return timedOut ? nil : out
    }

    /// Decisions (Text/TermDecision.swift): one call for `text`, one digit per proposal by
    /// constrained decoding. The prompt and the first forced "1: " are one prefill; each further
    /// item is one pass over the chosen digit and its forced "\n2: ". Only the digits 0…n of an
    /// item's options are compared, so the answer is never malformed.
    func decide(_ text: String, proposals: [Proposal], app: DecisionApp?, before: String) -> [Int]? {
        guard !proposals.isEmpty else { return nil }
        if decidesVariants && decisionFixed == nil {
            let cache = model.makeCache()
            prefill(tokens(DecisionPrompt.fixedPrefix(), includeBOS: true), into: cache)
            decisionFixed = cache
        }
        guard let decisionFixed else { return nil }
        let started = ProcessInfo.processInfo.systemUptime
        let cache = decisionFixed.map { $0.copy() }
        let part = tokens(DecisionPrompt.part(text, proposals, app: app, before: before))
        var input = part
        var stats = Stats(promptTokens: input.count)
        var choices: [Int] = []
        var probabilities: [[Double]] = []
        // prompt.decision's items, as this call builds them (for the trace).
        var items: [(forced: [Int], allowed: [Int])] = []
        for (i, proposal) in proposals.enumerated() {
            // A disposable call (a tail pass) ends between items, as a rewrite ends between passes.
            if CleanupInterrupt.check?() == true { return nil }
            let forced = tokenizer.encode(DecisionPrompt.answerPrefix(i))
            input += forced
            let allowed = Array(digits[0...min(proposal.options.count, 9)])
            let logits: MLXArray
            if let gemma = model as? Gemma4Model {
                logits = gemma.digitLogits(MLXArray(input.map(Int32.init)).reshaped(1, -1), cache: cache, digits: allowed)
                eval([logits] + cache.flatMap(\.arrays))
            } else {
                logits = take(prefill(input, into: cache)[0], MLXArray(allowed.map(Int32.init)))
            }
            if i == 0 { stats.prefillSeconds = ProcessInfo.processInfo.systemUptime - started }
            stats.passes += 1
            items.append((forced, allowed))
            let values = logits.asType(.float32).asArray(Float.self)
            let selected = DecisionSelection.local(logits: values, proposal: proposal)
            let best = selected.choice
            probabilities.append(selected.probabilities)
            choices.append(best)
            input = [allowed[best]]
        }
        stats.newTokens = choices.count
        stats.seconds = ProcessInfo.processInfo.systemUptime - started
        last = stats
        lastProbabilities = probabilities
        guard ReviewTrace.isRecording else { return choices }
        ReviewTrace.record("qwenDecisions", ["model": choice.key, "revision": loadedRevision, "location": "local",
            "input": text, "before": before, "promptTokens": prompt.decisionPrefix + part,
            "forcedTokens": items.map(\.forced), "allowedTokens": items.map(\.allowed),
            "selectedChoices": choices, "probabilities": probabilities,
            "outputMeaning": "constrained choices after DecisionSelection threshold; not rewritten text"])
        return choices
    }

    /// Prefills `reference` for a dictation being recorded, so its parts and its stop find it
    /// ready (the same call as at the stop, so the same numbers). Returns whether it prefilled.
    @discardableResult
    func prepare(_ reference: String) -> Bool {
        if reference.isEmpty || dictation?.reference == reference { return false }
        if answersWithEdits { return false }
        _ = base(reference)
        return true
    }

    /// Forgets the dictation's cached reference line.
    func endDictation() { dictation = nil }

    /// One forward pass on a copy of the fixed prefix (the dictation's reference stays): wakes the
    /// GPU path after an idle period (Worker.warmUp).
    func warm() { prefill([tokenizer.turnStart], into: fixed.map { $0.copy() }) }
}
