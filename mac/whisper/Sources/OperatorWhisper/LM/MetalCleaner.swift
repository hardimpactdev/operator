import Foundation
import Gemma4Metal

/// The cleanup model on this Mac. `Cleaner` runs it on MLX. `MetalCleaner` runs Gemma 4 E4B on the
/// Gemma4Metal engine. The worker holds one of them: never both sets of weights.
protocol LocalCleaner: CleanupModel {
    var choice: Cleaner.Choice { get }
    var loadedRevision: String { get }
    var prompt: PromptTokens { get }
    var speculative: Bool { get set }
    var draftLengths: [Int] { get set }
    var defaultDraftLengths: [Int] { get }
    var last: Cleaner.Stats { get }
    var lastProbabilities: [[Double]] { get }
    @discardableResult func prepare(_ reference: String) -> Bool
    func endDictation()
    func warm()
    func prepareLayout()
    func layout(_ input: [Int], copy: [Int], limit: Int) -> String?
}

extension Cleaner: LocalCleaner {}

/// Which engine runs the cleanup model. MLX unless the opt-in asks for Metal.
enum CleanupBackend: String {
    case mlx, metal

    static let kernels = "gemma-kernels.metallib"
    /// The one model the Metal engine runs.
    static let model = "gemma4-e4b"
    /// `OPERATOR_CLEANUP_BACKEND=metal|mlx` decides when it is set. Otherwise `loadCleanup`'s
    /// `cleanupBackend` field does (Settings → General). Independent of `OPERATOR_COHERE_BACKEND`.
    static let forced = ProcessInfo.processInfo.environment["OPERATOR_CLEANUP_BACKEND"].flatMap(CleanupBackend.init)

    static func requested(_ field: Any?) -> CleanupBackend { forced ?? (field as? String).flatMap(CleanupBackend.init) ?? .mlx }
}

/// `Cleaner`'s prompts, prefixes and decoding rules on the Metal engine. The engine keeps one cache;
/// each fixed prefix is a saved snapshot of it (the rewrite prompt, a dictation's reference line after
/// it, the decision prompt, the layout prompt), restored when a call needs another one. A call writes
/// only after its prefix, so an ended or failed call leaves every prefix intact. Runs on the worker's queue only.
final class MetalCleaner: LocalCleaner {
    let choice: Cleaner.Choice
    let loadedRevision: String
    let prompt: PromptTokens
    private let engine: GemmaEngine
    private var tokenizer: any CleanupTokenizer { prompt.tokenizer }
    private let stop: Set<Int>
    private let fixed: GemmaEngine.Snapshot
    private var layoutFixed: GemmaEngine.Snapshot?
    private var decisionFixed: GemmaEngine.Snapshot?
    private var dictation: (reference: String, cache: GemmaEngine.Snapshot)?
    private let digits: [Int]

    var speculative = true
    /// A pass costs the same for two rows as for eight, so drafts fill 8-row tiles.
    let defaultDraftLengths = [7, 7, 15, 23]
    var draftLengths: [Int]
    /// Transcript tokens appended to the prompt's own pass, before the last tile is filled.
    private static let promptDraft = 16
    private(set) var last = Cleaner.Stats()
    private(set) var lastProbabilities: [[Double]] = []
    let answersWithEdits: Bool
    private(set) var decides = false
    private(set) var decidesVariants = false
    var filtersProfanity: Bool { prompt.filtersProfanity }

    /// Throws when the Metal engine cannot run this model here: not Gemma 4 E4B, no kernels beside the
    /// worker, weights that are not the 4-bit safetensors, or a mode it has no prompt for. The worker
    /// then loads MLX. Nothing of a failed load stays allocated.
    init(choice: Cleaner.Choice, directory: URL, prompt shared: PromptTokens? = nil) throws {
        guard choice.key == CleanupBackend.model else { throw WorkerError("the Metal engine runs Gemma 4 E4B only") }
        loadedRevision = directory.lastPathComponent
        self.choice = choice
        if let shared, shared.filtersProfanity == Cleaner.profanityFilterDefault {
            prompt = shared
        } else {
            prompt = try PromptTokens(directory: directory, profanityFilter: Cleaner.profanityFilterDefault)
        }
        let prompt = self.prompt
        answersWithEdits = Cleaner.editsDefault
        digits = prompt.digits
        let decides = answersWithEdits && Cleaner.decisionsDefault && digits.count == 10
        guard decides || !answersWithEdits else { throw WorkerError("the Metal engine has no edit-list mode") }
        stop = [prompt.tokenizer.turnEnd, prompt.tokenizer.endOfText]
        draftLengths = defaultDraftLengths
        do {
            engine = try GemmaEngine(folder: directory, metallib: executableDirectory().appendingPathComponent(CleanupBackend.kernels))
            let prefix = decides ? prompt.decisionPrefix : prompt.rewriteFixed
            _ = try engine.append(prefix, predictions: 0)
            fixed = try engine.snapshot()
        } catch { throw WorkerError(error.localizedDescription) }
        self.decides = decides
        if decides { decisionFixed = fixed }
        decidesVariants = !answersWithEdits && Cleaner.decisionsDefault && digits.count == 10
        // Decisions never generate text (see Cleaner.init).
        guard !decides else {
            speculative = false
            return
        }
        // Self-check, and the first passes: drafted windows must give the tokens one-token steps give.
        let input = prompt.tokens(CleanupPrompt.part("um we use quen in the towery app", before: ""))
        let sources = [tokenizer.encode("We use Qwen in the Tauri app, and it works well for us.") + [tokenizer.turnEnd]]
        do {
            let windows = try generate(fixed, input: input, sources: sources, limit: 64, deadline: .infinity, started: 0)
            speculative = false
            let steps = try generate(fixed, input: input, sources: sources, limit: 64, deadline: .infinity, started: 0)
            speculative = windows != nil && windows == steps
        } catch { throw WorkerError(error.localizedDescription) }
        if !speculative {
            try? FileHandle.standardError.write(contentsOf: Data(
                "operator-stt: speculative decoding is off: a verified window differs from one-token steps\n".utf8))
        }
        last = Cleaner.Stats()
    }

    // MARK: CleanupModel

    func complete(_ text: String, reference: String, before: String, alternatives: [Alternative], deadline: TimeInterval) -> String? {
        // Decisions answer through `decide`; this mode has no text prompt.
        guard !answersWithEdits else { return nil }
        let started = ProcessInfo.processInfo.systemUptime
        let (refPrefix, langLine) = ProfanityFilter.splitReference(reference)
        let partTokens = prompt.tokens(CleanupPrompt.part(text, before: before, alternatives: alternatives))
        let input = (langLine.isEmpty ? [] : tokenizer.encode(langLine)) + partTokens
        let textTokens = tokenizer.encode(text)
        // Cleaner.complete's cap and drafts.
        let limit = textTokens.count * 2 + 32
        let swapped = alternatives.isEmpty ? [] : (0..<Alternatives.optionsPerSpot).map {
            tokenizer.encode(Alternatives.substituted(text, alternatives, option: $0)) + [tokenizer.turnEnd]
        }
        let sources = [textTokens + [tokenizer.turnEnd], tokenizer.encode(refPrefix), tokenizer.encode(before)].filter { !$0.isEmpty } + swapped
        let reply = attempt("rewrite") { () throws -> String? in
            guard let base = try base(refPrefix, deadline: deadline) else { return nil }
            return try generate(base, input: input, sources: sources, limit: limit, deadline: deadline, started: started).map { tokenizer.decode($0) }
        }
        guard ReviewTrace.isRecording else { return reply }
        ReviewTrace.record("qwenRewrite", status: reply == nil ? "failed" : "completed", [
            "model": choice.key, "revision": loadedRevision, "location": "local", "engine": CleanupBackend.metal.rawValue,
            "input": text, "output": reply as Any? ?? NSNull(), "reference": reference, "before": before,
            "promptTokens": prompt.rewritePrefix(refPrefix) + input, "promptAvailability": "exact tokens",
        ])
        return reply
    }

    func decide(_ text: String, proposals: [Proposal], app: DecisionApp?, before: String) -> [Int]? {
        guard !proposals.isEmpty, decides || decidesVariants else { return nil }
        let started = ProcessInfo.processInfo.systemUptime
        let part = prompt.tokens(DecisionPrompt.part(text, proposals, app: app, before: before))
        var items: [(forced: [Int], allowed: [Int])] = []
        var probabilities: [[Double]] = []
        var stats = Cleaner.Stats(promptTokens: part.count)
        let choices = attempt("decision") { () throws -> [Int]? in
            let ended = { CleanupInterrupt.check?() == true }
            if decisionFixed == nil {
                // Saved only when every pass ran: an ended call leaves no partial prefix, and the next call builds it.
                try engine.restore(nil)
                guard try engine.append(prompt.decisionPrefix, predictions: 0, interrupted: ended) != nil else { return nil }
                decisionFixed = try engine.snapshot()
            }
            try engine.restore(decisionFixed)
            var input = part
            var choices: [Int] = []
            var index = 0
            while index < proposals.count {
                // A disposable call (a tail pass) ends between batches and between a batch's passes.
                if ended() { return nil }
                // Speculatively batch remaining proposals assuming default choice 0 ("keep original").
                // Because GemmaEngine is row-exact, every proposal up to and including the first non-zero
                // choice matches sequential evaluation bit-for-bit; on mismatch we truncate and re-batch.
                let batchStartPos = engine.position
                var batchTokens = input
                var batchEntries: [(forced: [Int], allowed: [Int], queryOffset: Int)] = []
                var maxAllowed = 0
                let limit = min(proposals.count, index + 16)
                for j in index..<limit {
                    let forced = tokenizer.encode(DecisionPrompt.answerPrefix(j))
                    let allowed = Array(digits[0...min(proposals[j].options.count, 9)])
                    let addition = (j == index ? [] : [digits[0]]) + forced
                    if !batchEntries.isEmpty {
                        let firstQ = batchEntries[0].queryOffset
                        let nextLen = batchTokens.count + addition.count
                        // Keep all query positions inside the final `maxRows` window and within `maxPositions`.
                        if nextLen - firstQ > GemmaEngine.maxRows || batchStartPos + nextLen > GemmaEngine.maxPositions {
                            break
                        }
                    }
                    batchTokens += addition
                    batchEntries.append((forced, allowed, batchTokens.count - 1))
                    maxAllowed = max(maxAllowed, allowed.count)
                }
                let scoreRows = Array(digits[0..<maxAllowed])
                let queryOffsets = batchEntries.map(\.queryOffset)
                guard let allLogits = try engine.scores(after: batchTokens, at: queryOffsets, rows: scoreRows, interrupted: ended) else {
                    return nil
                }
                if index == 0 { stats.prefillSeconds = ProcessInfo.processInfo.systemUptime - started }
                stats.passes += 1
                var mismatched = false
                for (k, entry) in batchEntries.enumerated() {
                    let proposal = proposals[index + k]
                    let logits = Array(allLogits[k].prefix(entry.allowed.count))
                    items.append((entry.forced, entry.allowed))
                    let selected = DecisionSelection.local(logits: logits, proposal: proposal)
                    probabilities.append(selected.probabilities)
                    choices.append(selected.choice)
                    if k < batchEntries.count - 1 && selected.choice != 0 {
                        // Speculated choice 0 was wrong: roll back rows after this answer prefix and continue.
                        engine.truncate(to: batchStartPos + entry.queryOffset + 1)
                        index += k + 1
                        input = [entry.allowed[selected.choice]]
                        mismatched = true
                        break
                    }
                }
                if !mismatched {
                    index += batchEntries.count
                    if let lastEntry = batchEntries.last, let lastChoice = choices.last {
                        input = [lastEntry.allowed[lastChoice]]
                    }
                }
            }
            return choices
        }
        guard let choices else { return nil }
        stats.newTokens = choices.count
        stats.seconds = ProcessInfo.processInfo.systemUptime - started
        last = stats
        lastProbabilities = probabilities
        guard ReviewTrace.isRecording else { return choices }
        ReviewTrace.record("qwenDecisions", ["model": choice.key, "revision": loadedRevision, "location": "local",
            "engine": CleanupBackend.metal.rawValue, "input": text, "before": before, "promptTokens": prompt.decisionPrefix + part,
            "forcedTokens": items.map(\.forced), "allowedTokens": items.map(\.allowed),
            "selectedChoices": choices, "probabilities": probabilities,
            "outputMeaning": "constrained choices after DecisionSelection threshold; not rewritten text"])
        return choices
    }

    // MARK: LocalCleaner

    func prepareLayout() {
        guard !answersWithEdits, layoutFixed == nil else { return }
        layoutFixed = attempt("layout prefix") {
            try engine.restore(nil)
            _ = try engine.append(prompt.layoutFixed, predictions: 0)
            return try engine.snapshot()
        }
    }

    func layout(_ input: [Int], copy: [Int], limit: Int) -> String? {
        prepareLayout()
        guard let layoutFixed else { return nil }
        let started = ProcessInfo.processInfo.systemUptime
        return attempt("layout") {
            try generate(layoutFixed, input: input, sources: [copy + [tokenizer.turnEnd]], limit: limit, deadline: .infinity, started: started)
                .map { tokenizer.decode($0) }
        }
    }

    @discardableResult
    func prepare(_ reference: String) -> Bool {
        if reference.isEmpty || dictation?.reference == reference || answersWithEdits { return false }
        return attempt("reference") { try base(reference, deadline: .infinity) != nil } ?? false
    }

    func endDictation() { dictation = nil }

    func warm() {
        _ = attempt("warm-up") { () throws -> Bool in
            try engine.restore(fixed)
            try engine.warm(tokenizer.turnStart)
            return true
        }
    }

    // MARK: Decoding

    /// A failure of the engine is logged and the call has no answer, as for a call that ran out of time.
    private func attempt<T>(_ what: String, _ body: () throws -> T?) -> T? {
        do { return try body() } catch {
            try? FileHandle.standardError.write(contentsOf: Data("operator-stt: Metal cleanup (\(what)): \(error.localizedDescription)\n".utf8))
            return nil
        }
    }

    private func ended(_ deadline: TimeInterval) -> Bool {
        ProcessInfo.processInfo.systemUptime > deadline || CleanupInterrupt.check?() == true
    }

    /// The prefix for this reference line: the fixed prefix plus the line. Nil when the call ended
    /// while the line was prefilled; nothing is kept then.
    private func base(_ reference: String, deadline: TimeInterval) throws -> GemmaEngine.Snapshot? {
        let line = reference.isEmpty ? [] : tokenizer.encode(reference)
        if line.isEmpty { return fixed }
        if let dictation, dictation.reference == reference { return dictation.cache }
        try engine.restore(fixed)
        guard try engine.append(line, predictions: 0, interrupted: { ended(deadline) }) != nil else { return nil }
        let cache = try engine.snapshot(after: fixed)
        dictation = (reference, cache)
        return cache
    }

    /// Greedy tokens after `input` on `prefix` until a stop token or `limit` tokens. Nil when `deadline`
    /// passed or the call was ended. With `speculative`, drafts from `sources` ride along and each is
    /// kept only when the preceding greedy choice is that token.
    private func generate(_ prefix: GemmaEngine.Snapshot, input: [Int], sources: [[Int]], limit: Int, deadline: TimeInterval,
                          started: TimeInterval) throws -> [Int]? {
        // Ended before it began: not even the prompt's pass.
        if CleanupInterrupt.check?() == true { return nil }
        try engine.restore(prefix)
        var stats = Cleaner.Stats(promptTokens: input.count)
        var lookup = PromptLookup(sources: sources, lengths: draftLengths)
        // Rows that would pad the prompt's last tile carry more of the transcript instead.
        // Drafts are optional: near the position limit they shrink so the reply itself still fits.
        let room = speculative ? Self.promptDraft + (8 - (input.count + Self.promptDraft) % 8) % 8 : 0
        var guesses = Array((sources.first ?? []).prefix(GemmaEngine.draftRoom(room, position: engine.position, rows: input.count)))
        guard var choices = try engine.append(input + guesses, predictions: guesses.count + 1, interrupted: { ended(deadline) }) else { return nil }
        stats.prefillSeconds = ProcessInfo.processInfo.systemUptime - started
        var out: [Int] = []
        var timedOut = false
        decoding: while true {
            stats.drafted += guesses.count
            var kept = 0
            while kept < guesses.count, guesses[kept] == choices[kept] {
                stats.accepted += 1
                if stop.contains(guesses[kept]) { break decoding }
                out.append(guesses[kept])
                if out.count >= limit { break decoding }
                kept += 1
            }
            // Rows after the first wrong guess never happened.
            engine.truncate(to: engine.position - (guesses.count - kept))
            let next = choices[kept]
            if stop.contains(next) { break }
            out.append(next)
            if out.count >= limit { break }
            if ended(deadline) {
                timedOut = true
                break
            }
            let fits = GemmaEngine.draftRoom(min(GemmaEngine.maxPredictions - 2, limit - out.count), position: engine.position, rows: 1)
            guesses = speculative && fits > 0 ? lookup.draft(after: out, count: fits) : []
            guard let verified = try engine.append([next] + guesses, predictions: guesses.count + 1) else { return nil }
            choices = verified
            stats.passes += 1
        }
        stats.newTokens = out.count
        stats.seconds = ProcessInfo.processInfo.systemUptime - started
        last = stats
        return timedOut ? nil : out
    }
}
