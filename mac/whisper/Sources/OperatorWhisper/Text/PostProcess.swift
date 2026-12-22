import Foundation

/// Optional cleanup of dictation by a local language model (Settings → Post-processing).
/// The model gets the transcript after the rule-based filler cleanup; CleanupGuard decides
/// whether its reply is used. Pure Swift: the model is behind `CleanupModel`, so the pipeline
/// and pause handling are tested with a fake one (whisper-checks).

/// A model that completes one cleanup prompt (Cleaner.swift on MLX).
protocol CleanupModel: AnyObject {
    /// The reply to `CleanupPrompt`'s prompt for `text`, or nil when `deadline` (uptime seconds)
    /// passed first. `reference` is the "Reference: ..." line, shared by one dictation's parts;
    /// `alternatives` Whisper's for this text (the "Unsure:" line).
    func complete(_ text: String, reference: String, before: String, alternatives: [Alternative], deadline: TimeInterval) -> String?
    /// Dictation languages the model cleans (Whisper's detected language); others are skipped.
    var languages: Set<String> { get }
    /// The model answers with edits (Text/EditMap.swift) instead of the rewritten text.
    var answersWithEdits: Bool { get }
    var filtersProfanity: Bool { get }
    /// The model decides Dictionary proposals (Text/TermDecision.swift): `decide` answers.
    var decides: Bool { get }
    /// One choice per proposal (0 keeps the heard words, n takes option n), or nil without an answer.
    /// `app`: the app being dictated into; `before`: the dictation's earlier sentences (the prompt
    /// uses them with DecisionPrompt's `before` part).
    func decide(_ text: String, proposals: [Proposal], app: DecisionApp?, before: String) -> [Int]?
    /// Sentence rewrite: `decide` also answers, for sounds-like variants only (Text/TermNotes.swift).
    var decidesVariants: Bool { get }
}

extension CleanupModel {
    var languages: Set<String> { CleanupPrompt.languages }
    var answersWithEdits: Bool { false }
    var filtersProfanity: Bool { false }
    var decides: Bool { false }
    var decidesVariants: Bool { false }
    func decide(_ text: String, proposals: [Proposal], app: DecisionApp?, before: String) -> [Int]? { nil }
}

/// Private per-run evidence, never a status/log payload. Limits apply before worker emission.
struct CleanupDiagnostic {
    static let textLimit = 4096
    static let limit = 16
    var request = ""
    var model = ""
    var operation: String
    var category: String
    var reason: String
    var source: String
    var input: String
    var attempted: String?
    var kept: String
    var corrections: [CleanupGuard.Applied]
    var seconds: Double

    func json(part: Int) -> [String: Any] {
        var truncated = false
        func bounded(_ value: String) -> String {
            if value.count > Self.textLimit { truncated = true }
            return String(value.prefix(Self.textLimit))
        }
        var result: [String: Any] = ["request": String(request.prefix(128)), "model": String(model.prefix(80)),
            "part": part, "operation": operation, "category": category, "reason": String(reason.prefix(512)),
            "source": bounded(source), "modelInput": bounded(input), "kept": bounded(kept), "seconds": seconds,
            "corrections": corrections.prefix(32).map { ["heard": String($0.heard.prefix(160)), "chosen": String($0.chosen.prefix(160))] }]
        if let attempted { result["attemptedResponse"] = bounded(attempted) }
        result["truncated"] = truncated
        return result
    }
}

/// Bounded failures of every attempted part, including drafts replaced before the final result.
/// One recording owns this journal; completed/late recordings cannot clear another's evidence.
struct CleanupDiagnosticJournal {
    private var request: String?
    private var parts: [[String: Any]] = [], layouts: [[String: Any]] = []
    private var partIndex = 0, layoutIndex = 0, omitted = 0, layoutsOmitted = 0

    mutating func record(_ diagnostic: CleanupDiagnostic?, request id: String, layout: Bool = false) {
        if request != id { self = Self(); request = id }
        let index = layout ? layoutIndex : partIndex
        if layout { layoutIndex += 1 } else { partIndex += 1 }
        guard var diagnostic else { return }
        diagnostic.request = id
        let entry = diagnostic.json(part: index)
        if layout {
            if layouts.count < CleanupDiagnostic.limit { layouts.append(entry) } else { layoutsOmitted += 1 }
        } else {
            if parts.count < CleanupDiagnostic.limit { parts.append(entry) } else { omitted += 1 }
        }
    }

    func annotate(_ summary: inout [String: Any], request id: String) {
        guard request == id else { return }
        if !parts.isEmpty {
            summary["diagnostics"] = parts
            summary["diagnosticsOmitted"] = omitted
        }
        if !layouts.isEmpty {
            var value = summary["layout"] as? [String: Any] ?? [:]
            value["diagnostics"] = layouts
            value["diagnosticsOmitted"] = layoutsOmitted
            summary["layout"] = value
        }
    }

    mutating func discard(_ id: String) { if request == id { self = Self() } }
}

struct PostOutcome {
    enum Status: String {
        /// The model changed the text and the guard accepted it.
        case cleaned
        /// The model returned the text as it was.
        case unchanged
        /// The guard rejected the change: the transcript is kept.
        case kept
        /// The model did not finish in time; default replacements may remain.
        case timeout
        /// Not a supported language, or no text.
        case skipped
    }

    /// The text to use, including default replacements that remain after a timeout.
    var text: String
    var status: Status
    var reason: String
    var seconds: Double
    /// Whisper's alternatives given to the model, and those the cleaned text uses.
    var offered: [Alternative] = []
    var applied: [CleanupGuard.Applied] = []
    /// Edits mode: the text the model got (before global edits; the mapping's key) and the edits accepted for it.
    var input: String?
    var edits: [Edit] = []
    /// Edits mode: Dictionary candidates the model got (Text/TermShortlist.swift), "heard → term".
    var shortlist: [String] = []
    /// Decisions mode: what the model decided for each proposal (Text/TermDecision.swift).
    var decisions: [Decision] = []
    var diagnostic: CleanupDiagnostic?
}

final class PostProcessor {
    /// No time limit (the model gets all the time it needs, during the
    /// recording and after the stop; its text is always used, subject to the guard). Only the
    /// cleaner's output-token cap stops a runaway reply (Cleaner: 2 × the input's tokens + 32).
    static let timeout: TimeInterval = .infinity
    static let stopTimeout: TimeInterval = timeout

    let model: CleanupModel
    let fillers: [String: [String]]
    /// Reference terms: the Dictionary, then screen-context words (the rewrite prompt's line).
    let terms: [String]
    /// The Dictionary words alone. Edits and decisions only ever put these in the text, spelled as
    /// here; screen-context words never (a screen word turned "Operator" into "Droinat").
    let dictionary: [String]
    let reference: String
    let timeout: TimeInterval
    /// Edits mode: the Dictionary terms by sound (Text/TermShortlist.swift).
    private(set) lazy var termIndex = TermShortlist.index(dictionary)
    /// Decisions: the Dictionary words for the term fix's proposals (Settings → Dictionary term
    /// fix), nil when it is off.
    var termFix: [String]?
    /// Decisions: the app being dictated into (name, macOS details, its Dictionary words).
    var app: DecisionApp?
    /// Common and very common words (Vocabulary's lists). With `termFix`, the rewrite gets the
    /// Dictionary proposals as "Unsure:" hints; without them it gets none.
    var common: (isCommon: (String) -> Bool, isVeryCommon: (String) -> Bool)?
    /// Dictionary notes and sounds-like variants (Text/TermNotes.swift).
    var notes: [TermNotes.Entry] = []
    private let clock: () -> TimeInterval

    /// `dictionary`: the Dictionary words among `terms` (nil: all of them).
    init(model: CleanupModel, rules: CleanupRules, terms: [String], dictionary: [String]? = nil, timeout: TimeInterval = PostProcessor.timeout,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.model = model
        fillers = rules.fillers
        // The reference has a separate budget, but every Dictionary entry must retain
        // its existing guard/profanity protection even when it did not fit that line.
        self.terms = dictionary.map { CleanupPrompt.referenceTerms($0 + terms) } ?? terms
        self.dictionary = dictionary ?? terms
        reference = CleanupPrompt.reference(terms)
        self.timeout = timeout
        self.clock = clock
    }

    /// Optional decoder top-1 vs top-2 logit margin threshold (`OPERATOR_CONFIDENT_MARGIN`): when set
    /// and a sentence has no Dictionary proposals, alternatives, or profanity edits, skip the rewrite LLM.
    static var confidentMarginThreshold: Float? {
        ProcessInfo.processInfo.environment["OPERATOR_CONFIDENT_MARGIN"].flatMap(Float.init)
    }

    /// Cleans one transcript (or one pause part). `text` is the rule-cleaned transcript;
    /// `language` Whisper's detected language; `before` the cleaned text of earlier parts.
    /// `alternatives`: Whisper's for this text (those whose words it still contains are offered).
    func run(_ source: String, language requestedLanguage: String, before: String = "",
             alternatives: [Alternative] = [], confidenceMargin: Float? = nil) -> PostOutcome {
        let language = TextLanguage.resolve(requestedLanguage, text: source)
        var text = model.filtersProfanity ? ProfanityFilter.clean(source, language: language, terms: terms) : source
        if model.answersWithEdits { return runEdits(text, language: language, before: before, mapping: EditMapping()) }
        let started = clock()
        var offered: [Alternative] = []
        var modelInput = text
        var attempted: String?
        func outcome(_ result: String, _ status: PostOutcome.Status, _ reason: String = "",
                     applied: [CleanupGuard.Applied] = []) -> PostOutcome {
            var o = PostOutcome(text: result, status: status == .unchanged && result != source ? .cleaned : status, reason: reason, seconds: clock() - started, offered: offered, applied: applied)
            if [.kept, .timeout, .skipped].contains(status), reason != "language" {
                o.diagnostic = CleanupDiagnostic(operation: "rewrite", category: status == .kept ? "guard" : "noResponse",
                    reason: reason, source: source, input: modelInput, attempted: attempted,
                    kept: result, corrections: applied, seconds: o.seconds)
            }
            ReviewTrace.record("cleanupValidation", kind: "deterministic", status: status.rawValue, [
                "input": source, "modelInput": modelInput, "attemptedOutput": attempted as Any? ?? NSNull(),
                "output": result, "reason": reason,
                "dictionaryChanges": applied.map { ["heard": $0.heard, "chosen": $0.chosen] },
            ])
            return o
        }
        if model.filtersProfanity, !text.contains(where: { $0.isLetter }) { return outcome(text, .unchanged) }
        // Cohere Transcribe 2 resolves "auto" natively; TextLanguage resolves it to "en"/"nl"/other,
        // leaving "auto" only for short indeterminate fragments (such as a single Dictionary name).
        // Confirmed other languages (French, German, …) still skip English/Dutch Dictionary proposals.
        let supportsTermFix = model.languages.contains(language) || language == "auto"
        guard model.filtersProfanity || supportsTermFix, text.contains(where: { $0.isLetter }) else {
            return outcome(text, .skipped, "language")
        }
        // Replaced by default (TermDecision.replaceStrong): Qwen gets the text with the term and the
        // heard words as its "Unsure:" alternative, so it goes back only when the sentence means a name.
        // Expanding the filter to other languages must not also expand the English/Dutch
        // phonetic Dictionary replacement rules into those languages.
        var proposed = supportsTermFix ? termProposals(text) : []
        // Sounds-like variants: the decision step settles them first, with their
        // notes, so the rewrite sees the term or the heard word and no hint for it. The rewrite
        // alone, even with the note, turned "the con artist" into Conn. No answer: they stay hints.
        var settled: [CleanupGuard.Applied] = []
        var kept: [(heard: String, term: String)] = []
        let variants = proposed.filter(\.variant)
        if model.decidesVariants, !variants.isEmpty {
            // A disposable call that was ended (a tail pass, `CleanupInterrupt`): no decision, no
            // rewrite and no result. Whatever the model answered while it was ended is dropped.
            if CleanupInterrupt.check?() == true { return outcome(text, .timeout, "interrupted") }
            let choices = model.decide(text, proposals: variants, app: app, before: before)
            if CleanupInterrupt.check?() == true { return outcome(text, .timeout, "interrupted") }
            if let choices, choices.count == variants.count {
                kept = zip(variants, choices).filter { $0.1 == 0 }.map { ($0.0.heard, $0.0.options[0]) }
                (text, settled) = TermDecision.settle(text, variants, choices)
                proposed = termProposals(text).filter { !$0.variant }
            }
        }
        let (input, proposals) = TermDecision.replaceStrong(text, proposed)
        modelInput = input
        let back = proposals.filter { $0.replaced != nil }.map { Alternative(heard: $0.heard + $0.suffix, options: $0.options, gap: 0, notes: $0.meanings) }
        let hints = proposals.filter { $0.replaced == nil }.map { Alternative(heard: $0.heard + $0.suffix, options: $0.options, gap: 0, notes: $0.meanings) }
        offered = back + Alternatives.present(hints + alternatives, in: input, terms: terms)
        // The terms put in by default, as the history shows them ("Milu" → "Mealou"), unless Qwen went back.
        func defaults(_ applied: [CleanupGuard.Applied]) -> [CleanupGuard.Applied] {
            settled + proposals.compactMap { p in
                guard let heard = p.replaced, !applied.contains(where: { $0.heard == p.heard + p.suffix }) else { return nil }
                return CleanupGuard.Applied(heard: heard + p.suffix, chosen: p.heard + p.suffix)
            }
        }
        // Without Qwen's text (no reply, or the guard refused it) the defaults stay.
        func fallback(_ status: PostOutcome.Status, _ reason: String = "") -> PostOutcome {
            var result = input == text ? outcome(text, status, reason, applied: settled)
                : outcome(input, status == .unchanged ? .cleaned : status, reason, applied: defaults([]))
            if status == .timeout { result.input = text }
            return result
        }
        if let margin = confidenceMargin, let threshold = Self.confidentMarginThreshold,
           margin >= threshold, offered.isEmpty, settled.isEmpty, input == text, text == source {
            return outcome(text, .unchanged, "confident")
        }
        let modelReference = model.filtersProfanity ? ProfanityFilter.reference(reference, language: language) : reference
        guard let reply = model.complete(input, reference: modelReference, before: before, alternatives: offered,
                                         deadline: started + timeout) else {
            return fallback(.timeout)
        }
        attempted = reply
        ReviewTrace.record("cleanupCall", kind: "call", ["input": input, "output": reply,
            "reference": modelReference, "before": before,
            "alternatives": offered.map { ["heard": $0.heard, "options": $0.options] as [String: Any] }])
        // A kept variant stays as heard: the Reference line alone turns "the con artist" into Conn.
        let answer = TermNotes.keep(CleanupPrompt.output(reply, original: input), input: input, kept: kept)
        let cleaned = model.filtersProfanity ? ProfanityFilter.clean(answer, language: language, terms: terms) : answer
        if model.filtersProfanity, dictionary.contains(where: {
            !EditMap.matches($0, in: text, anyCase: true).isEmpty && EditMap.matches($0, in: cleaned, anyCase: true).isEmpty
        }) { return fallback(.kept, "dictionary-reference") }
        if cleaned == input { return fallback(.unchanged) }
        let guardFillers = language == "auto" ? Array(Set((fillers["en"] ?? []) + (fillers["nl"] ?? []))) : (fillers[language] ?? [])
        let verdict = CleanupGuard.check(original: input, cleaned: cleaned, language: language, terms: terms,
                                         fillers: guardFillers, alternatives: offered)
        guard verdict.accepted else { return fallback(.kept, verdict.reason) }
        return cleaned == text ? outcome(text, .unchanged, applied: settled) : outcome(cleaned, .cleaned, applied: defaults(verdict.applied) + verdict.applied)
    }

    /// The rewrite's Dictionary hints (2026-10-19): the decisions' term proposals, given as
    /// alternatives ("Milo" or "Mealou"), so Qwen weighs each from the sentence and the guard lets it
    /// pick one. The reference line alone left "Milo" a name. Since 2026-10-20 the strong ones are
    /// replaced by default and offered the other way round. None without the term fix or the word lists.
    func termProposals(_ text: String) -> [Proposal] {
        guard let common, termFix != nil || !notes.isEmpty else { return [] }
        // Without the term fix, only the sounds-like variants (Text/TermNotes.swift) are proposed.
        return TermDecision.proposals(text, index: termIndex, termFix: termFix, isCommon: common.isCommon,
                                      isVeryCommon: common.isVeryCommon, app: app, notes: notes)
            .filter { $0.kind == .term && (termFix != nil || $0.variant) }
    }

    static let fullTermList = ProcessInfo.processInfo.environment["OPERATOR_SHORTLIST"] == "off"

    /// Edits mode (Text/EditMap.swift): the model lists edits for `text`; each passes the guard on
    /// its own. Text `mapping` has seen is not sent again: it gets the stored result with the newer
    /// global edits; the model sees the text with the global edits known so far.
    func runEdits(_ text: String, language requestedLanguage: String, before: String = "", mapping: EditMapping) -> PostOutcome {
        if model.decides { return runDecisions(text, language: requestedLanguage, before: before, mapping: mapping) }
        let language = TextLanguage.resolve(requestedLanguage, text: text)
        let started = clock()
        var shortlistNames: [String] = []
        func outcome(_ result: String, _ status: PostOutcome.Status, _ reason: String = "", edits: [Edit] = []) -> PostOutcome {
            var o = PostOutcome(text: result, status: status, reason: reason, seconds: clock() - started)
            o.input = text
            o.edits = edits
            o.shortlist = shortlistNames
            return o
        }
        guard model.languages.contains(language) || language == "auto", text.contains(where: { $0.isLetter }) else {
            return outcome(text, .skipped, "language")
        }
        if let entry = mapping.entry(text) {
            mapping.noteReuse()
            return PostProcessor.settled(text, mapping.render(text), entry: entry, outcome: outcome)
        }
        let input = mapping.applyGlobals(text)
        // The Dictionary shortlist for this text: only sound-alike candidates reach the model.
        let shortlist = TermShortlist.candidates(input, index: termIndex, isCommon: mapping.isCommon, isVeryCommon: mapping.isVeryCommon)
        shortlistNames = shortlist.map { "\($0.heard) → \($0.term)" }
        // `OPERATOR_SHORTLIST=off` (measurements only): every term in the line instead.
        let line = PostProcessor.fullTermList ? (dictionary.isEmpty ? "" : "Terms: " + dictionary.joined(separator: ", ") + "\n")
            : TermShortlist.line(shortlist)
        // Only a sentence with Dictionary candidates or a repeated word reaches the model
        //: the rest skips it, which also keeps it out of the stop's wait.
        if !PostProcessor.fullTermList, !EditMap.needsModel(input, candidates: shortlist) {
            mapping.noteSkip()
            return outcome(input, input == text ? .unchanged : .cleaned)
        }
        guard let reply = model.complete(input, reference: line, before: before, alternatives: [],
                                         deadline: started + timeout) else {
            return outcome(input, input == text ? .timeout : .cleaned)
        }
        let fillers = language == "auto" ? Array(Set((fillers["en"] ?? []) + (fillers["nl"] ?? []))) : (fillers[language] ?? [])
        // The narrow task: a shortlisted span replaced by its Dictionary term, or a repeated word
        // removed. No other word may change ("ones" => "one", "snappier" => "snappy", a deleted "the"),
        // also with the full term list.
        let narrow: (Edit) -> Edit? = { EditMap.narrow($0, candidates: shortlist) }
        let entry = mapping.record(text, reply: reply, terms: dictionary, narrow: narrow) { original, candidate in
            let verdict = CleanupGuard.check(original: original, cleaned: candidate, language: language, terms: dictionary, fillers: fillers)
            return verdict.accepted && verdict.edits > 0 ? CleanupGuard.Verdict(accepted: false, reason: "word", edits: verdict.edits) : verdict
        }
        return PostProcessor.settled(text, mapping.render(text), entry: entry, outcome: outcome)
    }

    private static func settled(_ text: String, _ rendered: String, entry: EditMapping.Entry,
                                outcome: (String, PostOutcome.Status, String, [Edit]) -> PostOutcome) -> PostOutcome {
        var o = rendered != text ? outcome(rendered, .cleaned, "", entry.accepted)
            : outcome(text, entry.reason.isEmpty ? .unchanged : .kept, entry.reason, [])
        o.decisions = entry.decisions
        return o
    }

    /// Decisions (Text/TermDecision.swift): the deterministic proposals for `text`, then one model
    /// call that picks an option per proposal (none without proposals). Text `mapping` has seen is
    /// not sent again.
    func runDecisions(_ text: String, language requestedLanguage: String, before: String = "", mapping: EditMapping) -> PostOutcome {
        let language = TextLanguage.resolve(requestedLanguage, text: text)
        let started = clock()
        var proposals: [Proposal] = []
        func outcome(_ result: String, _ status: PostOutcome.Status, _ reason: String = "", edits: [Edit] = []) -> PostOutcome {
            var o = PostOutcome(text: result, status: status, reason: reason, seconds: clock() - started)
            o.input = text
            o.edits = edits
            o.shortlist = proposals.map { "\($0.heard) → \($0.options.joined(separator: "/"))" }
            return o
        }
        guard model.languages.contains(language) || language == "auto", text.contains(where: { $0.isLetter }) else {
            return outcome(text, .skipped, "language")
        }
        if let entry = mapping.entry(text) {
            mapping.noteReuse()
            return PostProcessor.settled(text, mapping.render(text), entry: entry, outcome: outcome)
        }
        proposals = TermDecision.proposals(text, index: termIndex, termFix: termFix, isCommon: mapping.isCommon, isVeryCommon: mapping.isVeryCommon,
                                           app: app, notes: notes)
        guard !proposals.isEmpty else {
            mapping.noteSkip()
            let rendered = mapping.applyGlobals(text)
            return outcome(rendered, rendered == text ? .unchanged : .cleaned)
        }
        // Replaced by default; Qwen is asked whether to go back (TermDecision.replaceStrong).
        let input: String
        (input, proposals) = TermDecision.replaceStrong(text, proposals)
        // No answer: keep the defaults, but neither cache nor report a model decision.
        // A later pause or stop pass must still ask Qwen to verify this sentence.
        guard let choices = model.decide(input, proposals: proposals, app: app, before: before),
              choices.count == proposals.count else {
            var o = outcome(mapping.applyGlobals(input), .timeout, "no response")
            o.applied = proposals.compactMap { p in p.replaced.map { CleanupGuard.Applied(heard: $0 + p.suffix, chosen: p.heard + p.suffix) } }
            o.diagnostic = CleanupDiagnostic(operation: "dictionary", category: "noResponse",
                reason: o.reason, source: text, input: input, attempted: nil, kept: o.text, corrections: o.applied, seconds: o.seconds)
            return o
        }
        let entry = mapping.record(input, proposals: proposals, choices: choices, terms: dictionary, key: text)
        return PostProcessor.settled(text, mapping.render(text), entry: entry, outcome: outcome)
    }

    /// An outcome again with the dictation's final mapping: global edits found later apply to
    /// text cleaned before them.
    static func rerender(_ part: PostOutcome, mapping: EditMapping) -> PostOutcome {
        guard let input = part.input, part.status != .skipped, part.status != .timeout || mapping.entry(input) != nil else { return part }
        var o = part
        let rendered = mapping.render(input)
        o.text = rendered
        if part.status == .timeout, let entry = mapping.entry(input) {
            o.status = rendered != input ? .cleaned : entry.reason.isEmpty ? .unchanged : .kept
            o.reason = entry.reason
            o.edits = rendered != input ? entry.accepted : []
            o.decisions = entry.decisions
        }
        if rendered != input {
            o.status = .cleaned
            let decided = mapping.entry(input)?.decided ?? []
            let used = mapping.globals.filter { !decided.contains($0.from.lowercased()) && !EditMap.matches($0.from, in: input, anyCase: true).isEmpty }
            for edit in used where !o.edits.contains(edit) { o.edits.append(edit) }
        }
        return o
    }

    /// The status of `parts` alone, as `combine` names a dictation's (`stopStatus`: the parts cleaned
    /// after the stop, so a tail that ran out of time shows even when earlier parts were cleaned).
    static func status(of parts: [PostOutcome]) -> PostOutcome.Status {
        let statuses = Set(parts.map(\.status))
        if parts.contains(where: { $0.status == .skipped && $0.diagnostic != nil }) { return .skipped }
        for status in [PostOutcome.Status.timeout, .kept, .cleaned, .unchanged] where statuses.contains(status) { return status }
        return .skipped
    }

    /// Applies cleanup to the worker's final transcript. Status describes model completion,
    /// independently of retained default replacements and corrections from other parts.
    static func finish(_ text: inout String, parts: [PostOutcome], earlier: Int, joined: Bool) -> [String: Any] {
        let original = text
        let combined = combine(original: original, parts: parts)
        text = combined.text
        if joined, text != original { text = Sentences.join(parts.map(\.text)) }
        var cleanup = combined.summary
        cleanup["status"] = combined.status.rawValue
        cleanup["seconds"] = parts.reduce(0) { $0 + $1.seconds }
        cleanup["stopSeconds"] = parts.dropFirst(earlier).reduce(0) { $0 + $1.seconds }
        if parts.count > earlier { cleanup["stopStatus"] = status(of: Array(parts.dropFirst(earlier))).rawValue }
        if text != original { cleanup["original"] = original }
        return cleanup
    }

    /// One dictation's result from its parts' outcomes (one part without pause transcription).
    /// `original` is the transcript without model cleanup; it stays the text unless a part was
    /// cleaned or retained deterministic corrections. Private diagnostics belong only in run history.
    static func combine(original: String, parts: [PostOutcome]) -> (text: String, status: PostOutcome.Status, summary: [String: Any]) {
        var counts: [String: Int] = [:]
        var reasons: [String] = []
        for part in parts {
            counts[part.status.rawValue, default: 0] += 1
            if !part.reason.isEmpty { reasons.append(part.reason) }
        }
        let changed = parts.contains { part in
            part.status == .cleaned || !part.applied.isEmpty || part.input.map { $0 != part.text } == true
        }
        let text = changed ? parts.map(\.text).filter { !$0.isEmpty }.joined(separator: " ") : original
        let completion = status(of: parts)
        let status: PostOutcome.Status = completion == .cleaned && text == original ? .unchanged : completion
        var summary: [String: Any] = ["parts": counts, "reasons": reasons]
        let failures = parts.enumerated().filter { $0.element.diagnostic != nil }
        if !failures.isEmpty {
            summary["diagnostics"] = failures.prefix(CleanupDiagnostic.limit).map { $0.element.diagnostic!.json(part: $0.offset) }
            summary["diagnosticsOmitted"] = max(0, failures.count - CleanupDiagnostic.limit)
        }
        // Whisper's alternatives: those offered to the model and those the result uses (text; the
        // app shows applied ones in the history tooltip and counts both in /status).
        let offered = parts.flatMap(\.offered)
        if !offered.isEmpty || parts.contains(where: { !$0.applied.isEmpty }) {
            let applied = text != original ? parts.flatMap(\.applied) : []
            summary["alternatives"] = [
                "offered": offered.map { ["heard": $0.heard, "options": $0.options, "gap": ($0.gap * 1000).rounded() / 1000] },
                "applied": applied.map { ["heard": $0.heard, "chosen": $0.chosen] },
            ]
        }
        // Edits mode: the edits the result uses (the history tooltip lists them).
        var edits: [Edit] = []
        for part in parts where part.status == .cleaned {
            for edit in part.edits where !edits.contains(where: { $0.from == edit.from && $0.to == edit.to }) { edits.append(edit) }
        }
        if text != original, !edits.isEmpty { summary["edits"] = edits.map(\.json) }
        // Decisions: every span the model decided, replaced or kept (the tooltip lists both).
        let decisions = parts.flatMap(\.decisions)
        if !decisions.isEmpty { summary["decisions"] = decisions.map(\.json) }
        return (text, status, summary)
    }
}
