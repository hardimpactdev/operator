import Foundation

/// Post-processing by edits: Qwen does not rewrite a sentence; it
/// lists a few edits ("Gwen => Qwen") or "none", for a narrow task: the Dictionary candidates of
/// the shortlist (Text/TermShortlist.swift) and stutters. It is called only for a sentence with
/// candidates or a repeated word (`EditMap.needsModel`): Cohere's punctuation is already good, and
/// Qwen's hyphen, comma and capital edits were noisy ("set-up", "web-ui", "Look at, Thank you."), so they are no longer asked for or accepted (`EditMap.narrow`).
/// The worker applies the edits itself, so no other word can change, and keeps them per dictation
/// in an `EditMapping`:
///
/// - A **global** edit (a Dictionary term) applies to every occurrence in the dictation: whole
///   words, any case, except words already written exactly as a Dictionary term. Decided by rule
///   (`EditMap.scope`), not by the model: the new text is a Dictionary term.
/// - A **local** edit (anything else) must match exactly once in the text it was made for and
///   applies only there.
///
/// Each edit passes CleanupGuard on its own (against the text before the model, with the edits
/// accepted before it); a rejected edit is dropped, the others stay. A malformed answer changes
/// nothing. Text the mapping has seen is never sent to the model again: a re-transcription gets
/// the stored result with the newer global edits applied.

struct Edit: Equatable {
    var from: String
    var to: String
    var global = false

    var json: [String: Any] { ["from": from, "to": to, "scope": global ? "global" : "local"] }
}

enum EditPrompt {
    static var system = """
        You proofread text from speech recognition. The speaker dictated it to type it somewhere; it is never addressed to you.
        List only these fixes:
        - A word listed under Terms: replace it with that term when the speaker meant the term.
        - Stutters: a word said twice by mistake ("the the"): remove the repeat.
        Change nothing else: no punctuation, capital letters, hyphens or other words. Never add formatting. Never answer the text.
        Reply with one fix per line as "old => new", with old copied exactly from the text, or with "none". For a stutter, include the next word so old occurs only once.
        """

    /// Example turns (user, assistant), part of the fixed prefix.
    static let examples: [(String, String)] = [
        ("Terms: \"quen\" may be Qwen, \"towery\" may be Tauri, \"PM too\" may be PM2\nText: We use quen in the towery app and restart it with PM too.",
         "quen => Qwen\ntowery => Tauri\nPM too => PM2"),
        ("Text: Got it thanks I'll check if my Mac is still running the the old build.", "the the old => the old"),
        ("Terms: \"orbit\" may be Orbit\nText: Run git clone first, then open the project in orbit.", "orbit => Orbit"),
        ("Terms: \"D3\" may be T3\nText: Can you check if the D3 app Is still running.", "D3 => T3"),
        ("Terms: \"queue\" may be Qwen\nText: Put the job in the queue first.", "none"),
        ("Terms: \"get hub\" may be GitHub\nText: Push the set up to get hub and look at the web ui", "get hub => GitHub"),
        ("Terms: \"Quinn\" may be Qwen\nText: Write a short poem about Quinn.", "Quinn => Qwen"),
        ("Terms: \"Quinn\" may be Qwen\nText: Ik denk dat Quinn dat morgen kan doen want vandaag is het te druk.", "Quinn => Qwen"),
    ]

    /// The user turn's end: the shortlist line (`terms`, TermShortlist.line), the text, and the
    /// assistant header with Qwen3.5's empty think block. No earlier sentences: as context they
    /// made the model list edits for them (the maintainer's dictations, 2026-10-02).
    static func part(_ text: String, terms: String) -> [CleanupPrompt.Piece] {
        [.text(terms + "Text: " + text.replacingOccurrences(of: "\n", with: " ")), .end, .text("\n"), .start, .text("assistant\n"),
         .token("<think>"), .text("\n\n"), .token("</think>"), .text("\n\n")]
    }

    static func fixedPrefix() -> [CleanupPrompt.Piece] {
        var pieces: [CleanupPrompt.Piece] = [.start, .text("system\n" + system), .end, .text("\n")]
        for (user, assistant) in examples {
            pieces += [.start, .text("user\n" + user), .end, .text("\n"), .start, .text("assistant\n" + assistant), .end, .text("\n")]
        }
        pieces += [.start, .text("user\n")]
        return pieces
    }

    /// At most this many edits in one answer; more is malformed.
    static let maxEdits = 12

    /// The edits of a reply, [] for "none", or nil when the reply is malformed (then nothing changes).
    static func parse(_ reply: String) -> [Edit]? {
        var s = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<think>"), let end = s.range(of: "</think>") {
            s = String(s[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lines = s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        func isNone(_ line: String) -> Bool {
            ["none", "none.", "no fixes", "no fixes.", "no changes", "no changes."].contains(line.lowercased())
        }
        var edits: [Edit] = []
        for raw in lines {
            if isNone(raw) { continue }
            var line = Substring(raw)
            // A list marker: "- ", "* ", "• ", "1. ", "2) ".
            if let first = line.first, "-*•".contains(first), line.dropFirst().first == " " { line = line.dropFirst(2) }
            if let dot = line.firstIndex(where: { $0 == "." || $0 == ")" }), dot > line.startIndex,
               line[..<dot].allSatisfy(\.isNumber), line[line.index(after: dot)...].first == " " {
                line = line[line.index(dot, offsetBy: 2)...]
            }
            var separator: Range<Substring.Index>?
            for mark in [" => ", "=>", " -> ", " → "] {
                let found = line.ranges(of: mark)
                if found.count > 1 { return nil }
                if let first = found.first { separator = first; break }
            }
            guard let separator else { return nil }
            func unquoted(_ part: Substring) -> String {
                var t = part.trimmingCharacters(in: .whitespaces)
                for (open, close) in [("\"", "\""), ("\u{201C}", "\u{201D}")] where t.count >= 2 && t.hasPrefix(open) && t.hasSuffix(close) {
                    t = String(t.dropFirst().dropLast())
                }
                return t
            }
            let from = unquoted(line[..<separator.lowerBound]), to = unquoted(line[separator.upperBound...])
            guard !from.isEmpty, !from.contains("=>") , !to.contains("=>") else { return nil }
            if from != to { edits.append(Edit(from: from, to: to)) }
        }
        return edits.count <= maxEdits ? edits : nil
    }
}

enum EditMap {
    /// Characters an edit may never add: formatting (backticks, markdown, brackets).
    static let formatting = Set("`*#_[]{}<>|~")

    /// Whether `edit` adds formatting the old text did not have.
    static func addsFormatting(_ edit: Edit) -> Bool {
        edit.to.contains { formatting.contains($0) && !edit.from.contains($0) }
    }

    private static func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

    /// The ranges of `needle` in `text` that start and end at word boundaries (a needle that starts
    /// or ends with a word character needs a non-word character, or the text's edge, beside it).
    /// `anyCase`: case-insensitive (global edits).
    static func matches(_ needle: String, in text: String, anyCase: Bool = false) -> [Range<String.Index>] {
        guard !needle.isEmpty else { return [] }
        var out: [Range<String.Index>] = []
        var from = text.startIndex
        let options: String.CompareOptions = anyCase ? [.caseInsensitive] : []
        while from < text.endIndex, let r = text.range(of: needle, options: options, range: from..<text.endIndex) {
            let startOK = !(needle.first.map(isWord) ?? false) || r.lowerBound == text.startIndex
                || !(isWord(text[text.index(before: r.lowerBound)]) || text[text.index(before: r.lowerBound)] == "-")
            let endOK = !(needle.last.map(isWord) ?? false) || r.upperBound == text.endIndex
                || !(isWord(text[r.upperBound]) || (text[r.upperBound] == "-" && text.index(after: r.upperBound) < text.endIndex
                    && isWord(text[text.index(after: r.upperBound)])))
            if startOK && endOK { out.append(r) }
            from = text.index(after: r.lowerBound)
        }
        return out
    }

    /// A local edit: `text` with its one match replaced, or nil when it matches zero or several times.
    static func applyLocal(_ edit: Edit, to text: String) -> String? {
        let found = matches(edit.from, in: text)
        guard found.count == 1 else { return nil }
        var to = edit.to
        // The model often ends `to` with a mark the text already has after `from` ("done" =>
        // "done." before "."): the text's mark stays, never two.
        let marks = Set(".?!,;:")
        if let last = to.last, marks.contains(last), edit.from.last != last, found[0].upperBound < text.endIndex,
           marks.contains(text[found[0].upperBound]) {
            to.removeLast()
        }
        var out = text
        out.replaceSubrange(found[0], with: to)
        return tidy(out)
    }

    /// Lowercase words, for the checks below.
    static func plainWords(_ s: String) -> [String] {
        s.lowercased().split(whereSeparator: { !isWord($0) && $0 != "'" && $0 != "-" }).map(String.init)
    }

    /// Why `candidate` (after `edit`, from `before`) is wrong, beyond the guard: a repeated word
    /// the text did not have ("a a"), digits lost ("D3" => "DLF"), or a very common word (stop
    /// words and the 5,000 most common) turned into a reference term with other letters ("or" =>
    /// "Orbit"; "Gwen" => "Qwen" stays allowed). Nil when none.
    static func objection(_ edit: Edit, before: String, candidate: String, terms: [String], isCommon: (String) -> Bool) -> String? {
        func repeats(_ s: String) -> Int { let w = plainWords(s); return zip(w, w.dropFirst()).filter { $0 == $1 }.count }
        if repeats(candidate) > repeats(before) { return "repeat" }
        let lostDigit = edit.from.contains { $0.isNumber && !edit.to.contains($0) }
        if lostDigit { return "digits" }
        let from = plainWords(edit.from), to = plainWords(edit.to)
        if from.count == 1, to.count == 1, from != to, isCommon(from[0]),
           terms.contains(where: { $0.lowercased() == to[0] }) { return "common" }
        return nil
    }

    /// A word for stutter checks: lowercase letters and digits.
    private static func stutterKey(_ word: Substring) -> String { word.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// `text` with each word that repeats the word before it removed (the earlier one goes, so
    /// "I, I think" becomes "I think"), and how many went.
    static func withoutRepeats(_ text: String) -> (text: String, removed: Int) {
        let words = text.split(separator: " ")
        var out: [Substring] = []
        var removed = 0
        for (i, word) in words.enumerated() {
            let key = stutterKey(word)
            if i + 1 < words.count, !key.isEmpty, key == stutterKey(words[i + 1]) { removed += 1; continue }
            out.append(word)
        }
        return (out.joined(separator: " "), removed)
    }

    /// Whether a sentence needs the model: it has Dictionary candidates or a repeated word.
    static func needsModel(_ text: String, candidates: [TermShortlist.Candidate]) -> Bool {
        !candidates.isEmpty || withoutRepeats(text).removed > 0
    }

    /// The part of a model edit that is its task, or nil: a shortlisted span replaced by its term
    /// (only that changes: "D3 code => T3 Code" becomes "D3 code => T3 code"), or a repeated word
    /// removed. Punctuation, capitals, hyphens and other words in the edit are dropped.
    static func narrow(_ edit: Edit, candidates: [TermShortlist.Candidate]) -> Edit? {
        var to = edit.from
        for candidate in candidates where !matches(candidate.term, in: edit.to, anyCase: true).isEmpty {
            to = applyGlobal(Edit(from: candidate.heard, to: candidate.term), to: to)
        }
        if to != edit.from { return Edit(from: edit.from, to: to) }
        let (deduped, removed) = withoutRepeats(edit.from)
        if removed > 0, plainWords(edit.to) == plainWords(deduped) { return Edit(from: edit.from, to: deduped) }
        return nil
    }

    /// A global edit: every whole-word occurrence, in any case, replaced, except one written
    /// exactly as a term in `keep` (a Dictionary term is never changed into another).
    static func applyGlobal(_ edit: Edit, to text: String, keep: Set<String> = []) -> String {
        var out = text
        for r in matches(edit.from, in: text, anyCase: true).reversed() where !keep.contains(String(text[r])) {
            out.replaceSubrange(r, with: edit.to)
        }
        return out
    }

    /// Spacing after a deletion: no double spaces, none before punctuation, none at the edges.
    static func tidy(_ text: String) -> String {
        var out = text
        while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
        for mark in [",", ".", "?", "!", ";", ":"] { out = out.replacingOccurrences(of: " " + mark, with: mark) }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Leading and trailing punctuation of a word span.
    private static func edges(_ s: String) -> (lead: String, core: String, trail: String) {
        let lead = s.prefix { !isWord($0) }
        let rest = s.dropFirst(lead.count)
        let trail = String(rest.reversed().prefix { !isWord($0) }.reversed())
        return (String(lead), String(rest.dropLast(trail.count)), trail)
    }

    /// The edit with its scope decided by rule: global when, after dropping the words both sides
    /// share at their ends, one to three words change only in letters (no punctuation change) into a
    /// Dictionary term (`terms`, exact spelling). Everything else is local, unchanged (/// 2026-10-03: global only for Dictionary terms; names and screen words are not).
    static func scope(_ edit: Edit, terms: [String]) -> Edit {
        var a = edit.from.split(separator: " ").map(String.init), b = edit.to.split(separator: " ").map(String.init)
        while let x = a.first, let y = b.first, x == y, a.count > 1, b.count > 1 { a.removeFirst(); b.removeFirst() }
        while let x = a.last, let y = b.last, x == y, a.count > 1, b.count > 1 { a.removeLast(); b.removeLast() }
        guard (1...3).contains(a.count), (1...3).contains(b.count) else { return edit }
        let old = edges(a.joined(separator: " ")), new = edges(b.joined(separator: " "))
        guard old.lead == new.lead, old.trail == new.trail, !old.core.isEmpty, !new.core.isEmpty, old.core != new.core,
              old.core.contains(where: \.isLetter), new.core.allSatisfy({ isWord($0) || " -.'".contains($0) }),
              old.core.allSatisfy({ isWord($0) || " -.'’".contains($0) }) else { return edit }
        guard terms.contains(new.core) else { return edit }
        let global = Edit(from: old.core, to: new.core, global: true)
        // Never one that would apply to its own result again ("Qwen" → "Qwen Qwen").
        guard applyGlobal(global, to: new.core) == new.core else { return edit }
        return global
    }
}

/// One dictation's edits: the global ones, and the result for every text the model has seen.
final class EditMapping {
    struct Entry {
        /// The text after the model and the accepted edits (the global ones known then included).
        var output: String
        /// How many global edits `output` already had.
        var globalsAt: Int
        /// The edits accepted for this text, in order.
        var accepted: [Edit]
        var reason: String
        /// Decisions (Text/TermDecision.swift): what Qwen decided, and the spans it decided
        /// (lowercase): global edits never change those in this text.
        var decisions: [Decision] = []
        var decided: Set<String> = []
    }

    private(set) var globals: [Edit] = []
    private(set) var seen: [String: Entry] = [:]
    /// The Dictionary terms (exact spelling) of the last `record`: global edits never change them.
    private(set) var keep: Set<String> = []
    let isCommon: (String) -> Bool
    /// Stop words and the 5,000 most common words (the shortlist's name exception).
    let isVeryCommon: (String) -> Bool
    /// Model calls and reuses, for results and measurements.
    private(set) var calls = 0
    private(set) var reused = 0
    /// Texts that skipped the model (no candidates, no repeated word).
    private(set) var skipped = 0

    init(isCommon: @escaping (String) -> Bool = { _ in false }, isVeryCommon: ((String) -> Bool)? = nil) {
        self.isCommon = isCommon
        self.isVeryCommon = isVeryCommon ?? isCommon
    }

    func applyGlobals(_ text: String, from start: Int = 0, except decided: Set<String> = []) -> String {
        guard start < globals.count else { return text }
        return globals[start...].reduce(text) { decided.contains($1.from.lowercased()) ? $0 : EditMap.applyGlobal($1, to: $0, keep: keep) }
    }

    /// `text` with what the mapping knows: its stored result (with newer global edits), or all global edits.
    func render(_ text: String) -> String {
        guard let entry = seen[text] else { return applyGlobals(text) }
        return applyGlobals(entry.output, from: entry.globalsAt, except: entry.decided)
    }

    /// Stores Qwen's decisions for `text` (one choice per proposal; Text/TermDecision.swift): only
    /// chosen options change it, and only to a Dictionary term (`terms`, exact spelling) or, for a
    /// repeat, the word once; any other choice keeps the heard words. A chosen term is a global
    /// edit (`EditMap.scope`); global edits known before apply except to decided spans.
    /// `key`: the text as transcribed, when `text` already has the terms replaced by default
    /// (TermDecision.replaceStrong); the entry is stored under it.
    @discardableResult
    func record(_ text: String, proposals: [Proposal], choices: [Int], terms: [String], key: String? = nil) -> Entry {
        calls += 1
        keep = Set(terms)
        let allowed = zip(proposals, choices).map { p, c -> Int in
            guard c > 0, c <= p.options.count else { return 0 }
            let option = p.options[c - 1]
            // Replaced by default: going back to the heard words is the one other choice.
            if p.replaced != nil { return c }
            switch p.kind {
            case .term: return keep.contains(String(option.dropLast(p.suffix.count))) && option.hasSuffix(p.suffix) ? c : 0
            case .repeat: return c
            }
        }
        let (decidedText, decisions) = TermDecision.apply(text, proposals, choices: allowed)
        let decided = Set(proposals.map { $0.heard.lowercased() } + proposals.compactMap { $0.replaced?.lowercased() })
        var accepted: [Edit] = []
        for (proposal, decision) in zip(proposals, decisions) {
            guard let chosen = decision.chosen else { continue }
            if proposal.kind == .repeat {
                accepted.append(Edit(from: proposal.heard, to: chosen))
                continue
            }
            // Replaced by default and kept: an edit from the heard words, as if Qwen had chosen the term.
            let edit = EditMap.scope(Edit(from: proposal.replaced ?? proposal.heard, to: String(chosen.dropLast(proposal.suffix.count))), terms: terms)
            accepted.append(edit)
            if edit.global, !globals.contains(where: { $0.from.lowercased() == edit.from.lowercased() }) { globals.append(edit) }
        }
        let entry = Entry(output: applyGlobals(decidedText, except: decided), globalsAt: globals.count, accepted: accepted, reason: "",
                          decisions: decisions, decided: decided)
        seen[key ?? text] = entry
        return entry
    }

    func entry(_ text: String) -> Entry? { seen[text] }

    func noteReuse() { reused += 1 }

    func noteSkip() { skipped += 1 }

    /// Applies a model reply for `text`: parses it, narrows each edit to its task with `narrow`
    /// (nil: dropped as "task"), scopes it, checks it with `check` (original, candidate) and stores
    /// the result. Returns the entry.
    @discardableResult
    func record(_ text: String, reply: String, terms: [String], narrow: ((Edit) -> Edit?)? = nil,
                check: (String, String) -> CleanupGuard.Verdict) -> Entry {
        calls += 1
        keep = Set(terms)
        let input = applyGlobals(text)
        guard let edits = EditPrompt.parse(reply) else {
            let entry = Entry(output: input, globalsAt: globals.count, accepted: [], reason: "malformed")
            seen[text] = entry
            return entry
        }
        var current = input
        var accepted: [Edit] = []
        var reasons: [String] = []
        for reply in edits {
            if EditMap.addsFormatting(reply) { reasons.append("format"); continue }
            guard let raw = narrow.map({ $0(reply) }) ?? reply else { reasons.append("task"); continue }
            let edit = EditMap.scope(raw, terms: terms)
            let candidate = edit.global ? EditMap.applyGlobal(edit, to: current, keep: keep) : EditMap.applyLocal(edit, to: current)
            guard let candidate, candidate != current else { reasons.append("nomatch"); continue }
            if let objection = EditMap.objection(edit, before: current, candidate: candidate, terms: terms, isCommon: isVeryCommon) {
                reasons.append(objection)
                continue
            }
            let verdict = check(input, candidate)
            guard verdict.accepted else { reasons.append(verdict.reason); continue }
            current = candidate
            accepted.append(edit)
            if edit.global, !globals.contains(where: { $0.from.lowercased() == edit.from.lowercased() }) { globals.append(edit) }
        }
        let entry = Entry(output: current, globalsAt: globals.count, accepted: accepted,
                          reason: accepted.isEmpty && !reasons.isEmpty ? reasons[0] : "")
        seen[text] = entry
        return entry
    }
}

/// The edits of the dictation being cleaned. One dictation at a time: another dictation's request
/// starts a new mapping, as its hint starts a new window. A disposable request (a tail pass,
/// Text/SentenceWindow.swift) never does: it reads its own dictation's mapping, or gets one of its
/// own (`passing`) that lasts for that request only, so it cannot drop the edits another recording
/// has committed. Within the request that mapping stands where the stop's would: the stop always
/// has one, and what it does with it (`seen`) must happen in a tail pass too.
struct DictationEdits {
    private(set) var current: (id: String, map: EditMapping)?
    private var passing: (id: String, map: EditMapping)?

    mutating func mapping(for id: String, disposable: Bool = false, make: () -> EditMapping) -> EditMapping {
        if let current, current.id == id { return current.map }
        if disposable {
            if let passing, passing.id == id { return passing.map }
            let map = make()
            passing = (id, map)
            return map
        }
        let map = make()
        current = (id, map)
        return map
    }

    /// The mapping a request for `id` works with, if it has one: the dictation's, or for a
    /// disposable request its own.
    func mapping(of id: String, disposable: Bool = false) -> EditMapping? {
        if let current, current.id == id { return current.map }
        if disposable, let passing, passing.id == id { return passing.map }
        return nil
    }

    /// Edits: whether the model has seen `raw` (the stop sends such a sentence alone). It resolves
    /// the sentence's language first (`resolve`, which can settle the dictation's language for the
    /// sentences after it) and looks the sentence up after the filler rules (`clean`). Without a
    /// mapping nothing is resolved. A tail pass must do exactly what the stop does here, or the
    /// cleanup call that follows gets another language than the stop's.
    func seen(_ raw: String, id: String, disposable: Bool = false, resolve: (String) -> String, clean: (String, String) -> String) -> Bool {
        guard let map = mapping(of: id, disposable: disposable) else { return false }
        let stripped = Py.strip(raw)
        let language = resolve(stripped)
        return map.entry(Py.strip(clean(stripped, language))) != nil
    }

    /// The disposable request is over: nothing of it stays.
    mutating func endDisposable() { passing = nil }
    mutating func clear() { current = nil; passing = nil }
    mutating func end(_ id: String?) { if current?.id == id { current = nil } }
}
