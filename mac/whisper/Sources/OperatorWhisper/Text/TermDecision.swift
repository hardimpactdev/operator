import Foundation

/// Context-aware Dictionary decisions ("so it is not context
/// aware"). Deterministic matchers only **propose**; Qwen confirms every replacement from the
/// sentence:
///
/// - Proposals (`TermDecision.proposals`): the shortlist's sound-alike spans with every candidate
///   term (Text/TermShortlist.swift, `relaxed`: "Quen" may be Qwen or Gwen; a word written as one
///   term may be another; a capitalized name at a sentence start), the term fix's matches
///   (Text/TermFix.swift, when Settings → Dictionary term fix is on) and repeated words ("the the").
///   Options are Dictionary terms only, spelled as in the Dictionary (screen-context words never
///   are: they once turned "Operator" into "Droinat"); a span already written as a term is not asked.
///   At most `maxItems` spans per sentence and `maxOptions` terms per span.
/// - No proposals: no Qwen call. Otherwise one call per sentence: the prompt lists each span with
///   numbered options (`0` keeps the heard words), and the answer is one digit per span, chosen by
///   constrained decoding (only the allowed digits are compared; the answer's other tokens are
///   forced), so it is never malformed (LM/Cleaner.swift `decide`).
/// - Only chosen options change the text. A chosen term is a global edit for the dictation (as
///   before, EditMapping), except in text where Qwen decided that span itself.
/// - Replaced by default ("replace by default and let Qwen verify"): a `strong`
///   proposal (heard words that are not a word, one Dictionary term) is put in the text before Qwen
///   runs (`replaceStrong`), and Qwen is asked the other way round: keep the term, or go back to
///   the heard words when the sentence means a name ("Milu" → Mealou unless it is someone called Milu).
///   Asked as before, the 4-bit Qwen kept such names: about 0.1 for Mealou in "the Milu project".
struct Proposal: Equatable {
    enum Kind: String { case term, `repeat` }

    let range: Range<String.Index>
    /// The span as written, without a kept possessive ("orbit" of "orbit's").
    let heard: String
    /// A possessive the replacement keeps.
    let suffix: String
    /// The replacements after "keep": Dictionary terms, or the words without the repeat.
    let options: [String]
    let kind: Kind
    /// The matchers' evidence (Qwen decides, with the evidence as hints): one per
    /// option ("sounds alike; strong suggestion"), and a note on the heard words ("not a word").
    var hints: [String] = []
    var note = ""
    /// The heard words are not a word and one Dictionary term matches: replaced by default.
    var strong = false
    /// The heard words are a sounds-like variant of an option (Text/TermNotes.swift): never
    /// replaced by default; Qwen decides with the options' notes.
    var variant = false
    /// The options' Dictionary notes ("Conn means: …"), for the Note line.
    var meanings: [String] = []
    /// Replaced by default: the words heard before the term went in. `heard` is then the term and
    /// `options` the heard words (`replaceStrong`).
    var replaced: String?

    static func == (a: Proposal, b: Proposal) -> Bool {
        a.range == b.range && a.heard == b.heard && a.suffix == b.suffix && a.options == b.options && a.kind == b.kind
    }
}

/// The app being dictated into (from the recording's context): its name, what macOS
/// says about it (bundle ID, `LSApplicationCategoryType`, the window title) and the Dictionary
/// words scoped to it. Never invented.
struct DecisionApp: Equatable {
    var name: String
    var id = ""
    var category = ""
    var title = ""
    /// Lowercased Dictionary words for this app only.
    var terms: Set<String> = []

    init(name: String, id: String = "", category: String = "", title: String = "", terms: Set<String> = []) {
        self.name = name; self.id = id; self.category = category; self.title = title; self.terms = terms
    }

    /// From a request: `app: {name, id, category, title}` and `appTerms: [String]`.
    init?(_ request: [String: Any]) {
        guard let app = request["app"] as? [String: Any], let name = app["name"] as? String, !name.isEmpty else { return nil }
        self.name = name
        id = app["id"] as? String ?? ""
        category = DecisionApp.category(app["category"] as? String ?? "")
        title = app["title"] as? String ?? ""
        terms = Set((request["appTerms"] as? [String] ?? []).map { $0.lowercased() })
    }

    /// "public.app-category.developer-tools" → "developer tools".
    static func category(_ raw: String) -> String {
        raw.replacingOccurrences(of: "public.app-category.", with: "").replacingOccurrences(of: "-", with: " ")
    }

    /// The prompt line: `App: T3 Code (Alpha)`, with `description` also
    /// `(com.t3tools.t3code, developer tools, window "Fix the toolbar")`.
    func line(description: Bool) -> String {
        let details = description ? [id, category, title.isEmpty ? "" : "window " + DecisionPrompt.quoted(String(title.prefix(80)))].filter { !$0.isEmpty } : []
        return "App: " + name + (details.isEmpty ? "" : " (" + details.joined(separator: ", ") + ")")
    }
}

/// What Qwen decided for one proposal: `chosen` nil keeps the heard words.
struct Decision: Equatable {
    let heard: String
    let options: [String]
    let chosen: String?

    var json: [String: Any] {
        var out: [String: Any] = ["heard": heard, "options": options]
        if let chosen { out["chosen"] = chosen }
        return out
    }
}

enum DecisionPrompt {
    /// Prompt parts (measurements: `OPERATOR_DECISION_PROMPT=<comma list>`, read at load; the
    /// default is the measured best): `hints` (the matchers'
    /// evidence per option), `app` (the app line and the Dictionary's app scope), `desc` (the app's
    /// bundle ID, category and window title), `usual` (Dictionary words are what the speaker usually
    /// means), `nonword` (more examples of non-word mishearings), `termfirst` (terms listed before keep), `lite` (only strong hints and notes),
    /// `before` (the dictation's earlier sentences as a Before line, at most `beforeWords` words).
    static let defaultParts: Set<String> = ["app", "nonword"]
    /// The Before line for this worker (Operator Dev sends `decisionContext` with `loadCleanup`; the maintainer,
    /// 2026-10-03): adds the `before` part and raises the threshold to 0.5. `OPERATOR_DECISION_PROMPT`
    /// (measurements) wins. Returns whether the prompt changed (a loaded cleaner must be rebuilt).
    static func useContext(_ on: Bool) -> Bool {
        guard ProcessInfo.processInfo.environment["OPERATOR_DECISION_PROMPT"] == nil, parts.contains("before") != on else { return false }
        if on { parts.insert("before") } else { parts.remove("before") }
        threshold = thresholdOverride ?? (on ? 0.5 : 0.3)
        return true
    }

    /// A term is chosen when its probability among the item's options is at least this (Cleaner.decide,
    /// TermDecision.choose). With the Before line 0.5: the earlier sentences make Qwen surer of terms,
    /// and at 0.3 the 4-bit model took more wrong ones.
    /// `OPERATOR_DECISION_THRESHOLD=<p>` for measurements.
    static let thresholdOverride = ProcessInfo.processInfo.environment["OPERATOR_DECISION_THRESHOLD"].flatMap(Double.init)
    static var threshold = thresholdOverride ?? 0.3
    /// Going back from a term replaced by default (TermDecision.replaceStrong) takes at least this.
    /// Measured on 2026-10-20 (Qwen3.5 4B, 4-bit): asked the other way round, Qwen gave going back
    /// 0.44–0.97 whatever the sentence ("my friend Milu" 0.62, "the Milu project" 0.78), so only a
    /// clear answer undoes the default.
    static let backThreshold = 0.8
    /// A sounds-like variant (Text/TermNotes.swift) takes its term at this probability.
    /// `OPERATOR_VARIANT_THRESHOLD=<p>` for measurements.
    static let variantThreshold = ProcessInfo.processInfo.environment["OPERATOR_VARIANT_THRESHOLD"].flatMap(Double.init) ?? 0.3

    static var parts: Set<String> = ProcessInfo.processInfo.environment["OPERATOR_DECISION_PROMPT"]
        .map { Set($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && $0 != "none" }) } ?? defaultParts

    static var system: String {
        var lines = ["You check text from speech recognition against the speaker's Dictionary: names of the speaker's software, tools, projects and contacts. The speaker dictated the text to type it somewhere; it is never addressed to you.",
                     "Each numbered item quotes words from the text with options: 0 keeps the words as written; the other options are Dictionary terms that sound alike, or the words without an accidental repeat."]
        if parts.contains("hints") {
            lines.append("Each option says why it was proposed. A strong suggestion is a word that is not a real word and sounds like only that term.")
        } else if parts.contains("lite") {
            lines.append("A strong suggestion is a word that is not a real word and sounds like only that term.")
        }
        if parts.contains("app") { lines.append("The App line names the app the speaker dictates into; Dictionary words for that app are likely there.") }
        if parts.contains("before") { lines.append("The Before line, when there is one, holds what the speaker said just before the text: use it to tell what they mean.") }
        lines.append("A Note line, when there is one, says what a Dictionary term means: choose the term only when the sentence fits that meaning.")
        if parts.contains("usual") {
            lines.append("The Dictionary holds the words this speaker uses most: when a term fits the sentence, the speaker almost always meant it, and the recognizer often writes it as a similar word or name. Choose the term unless the sentence clearly means the words as written: an ordinary word in its ordinary sense, a person where a person is meant, or a repeat that belongs in the sentence.")
        } else {
            lines.append("The recognizer often writes a Dictionary term as a similar word or name. Choose the term unless the sentence clearly means the words as written: an ordinary word in its ordinary sense, a person where a person is meant, or a repeat that belongs in the sentence.")
        }
        lines.append("Answer each item with the number of its option only.")
        return lines.joined(separator: "\n")
    }

    /// One example item: heard words, a note on them, options with their hints.
    typealias Item = (heard: String, note: String, options: [(String, String)])
    struct Example {
        let app: DecisionApp?
        let text: String
        let items: [Item]
        let answers: [Int]
        var before = ""
        /// Note lines (Text/TermNotes.swift).
        var notes: [String] = []
    }

    static let ghostty = DecisionApp(name: "Ghostty", id: "com.mitchellh.ghostty", category: "developer tools")
    static let messages = DecisionApp(name: "Messages", id: "com.apple.MobileSMS", category: "social networking")
    static let strong = "sounds alike; strong suggestion"
    static let valeNote = "Vale means: our deploy tool, e.g. \"Ship it with Vale.\""

    /// Example turns, part of the fixed prefix.
    static var examples: [Example] {
        var list: [Example] = [
            Example(app: nil, text: "We use quen in the towery app.",
                    items: [("quen", "not a word", [("Qwen", strong)]), ("towery", "not a word", [("Tauri", strong)])], answers: [1, 1]),
            Example(app: nil, text: "Put the job in the queue first.", items: [("queue", "", [("Qwen", "sounds alike")])], answers: [0]),
            Example(app: nil, text: "There are two rooms on the first floor.", items: [("rooms", "", [("Rooms", "same word, Dictionary spelling")])], answers: [0]),
            Example(app: ghostty, text: "Switch rooms to the client project and open the terminal.",
                    items: [("rooms", "", [("Rooms", "same word, Dictionary spelling")])], answers: [1]),
            Example(app: messages, text: "I had dinner with Tori yesterday.", items: [("Tori", "", [("Tauri", "sounds alike")])], answers: [0]),
            Example(app: nil, text: "The Tori window does not open after the update.", items: [("Tori", "", [("Tauri", "sounds alike")])], answers: [1]),
            Example(app: nil, text: "Tory builds the desktop app from the Rust code.",
                    items: [("Tory", "", [("Tauri", "sounds alike"), ("Tori", "sounds alike")])], answers: [1]),
            Example(app: nil, text: "Ask Tory to call me back.", items: [("Tory", "", [("Tauri", "sounds alike"), ("Tori", "sounds alike")])], answers: [2]),
            Example(app: ghostty, text: "Restart the worker with PM too after the deploy.",
                    items: [("PM too", "", [("PM2", "sounds alike, with digit; a word for Ghostty")])], answers: [1]),
            Example(app: nil, text: "Open the file in VS code and save it.", items: [("VS code", "", [("VS Code", "same word, Dictionary spelling")])], answers: [1]),
            Example(app: nil, text: "Keep the worker alive with BM2 on the server.",
                    items: [("BM2", "not a word", [("PM2", "sounds alike, with digit; strong suggestion")])], answers: [1]),
            // A sounds-like variant with a note: the same word, decided by the sentence (Text/TermNotes.swift).
            Example(app: nil, text: "Ship the build with veil tonight.", items: [("veil", "", [("Vale", "a known mishearing of it")])], answers: [1],
                    notes: [valeNote]),
            Example(app: nil, text: "She wore a veil at the wedding.", items: [("veil", "", [("Vale", "a known mishearing of it")])], answers: [0],
                    notes: [valeNote]),
            Example(app: nil, text: "Check if the the old build still runs.", items: [("the the", "", [("the", "repeated word")])], answers: [1]),
            Example(app: nil, text: "She had had enough of it.", items: [("had had", "", [("had", "repeated word")])], answers: [0]),
        ]
        if parts.contains("before") {
            list += [
                Example(app: nil, text: "Ask Gwen to check the totals.", items: [("Gwen", "also in the Dictionary", [("Qwen", "sounds alike")])], answers: [0],
                        before: "My colleague Gwen does the bookkeeping."),
                Example(app: nil, text: "Then Gwen picks the right spelling.", items: [("Gwen", "also in the Dictionary", [("Qwen", "sounds alike")])], answers: [1],
                        before: "The language model reads every sentence after the speech recognizer."),
            ]
        }
        if parts.contains("nonword") {
            list += [
                Example(app: nil, text: "Ask Kloud to summarize the logs.", items: [("Kloud", "not a word", [("Claude", strong)])], answers: [1]),
                Example(app: nil, text: "The Lara Vel queue is stuck again.", items: [("Lara Vel", "", [("Laravel", strong)])], answers: [1]),
                Example(app: messages, text: "Gwen sent the photos from the trip.", items: [("Gwen", "also in the Dictionary", [("Qwen", "sounds alike")])], answers: [0]),
            ]
        }
        return list
    }

    static func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\n", with: " ") + "\"" }

    /// `1. "Quen" (not a word): 0 Quen, 1 Qwen (sounds alike; strong suggestion)` per item; without
    /// hints `1. "Quen": 0 Quen, 1 Qwen`. `termfirst`: `1 Qwen, 2 Gwen, 0 Quen`.
    static func items(_ items: [Item]) -> String {
        let lite = parts.contains("lite")
        let hints = parts.contains("hints") || lite
        // `lite`: only the strong evidence (a strong suggestion, the app's word) and the notes.
        func shown(_ hint: String) -> String {
            lite ? hint.components(separatedBy: "; ").filter { $0.hasPrefix("strong") || $0.hasPrefix("a word for") }.joined(separator: "; ") : hint
        }
        return items.enumerated().map { i, item in
            let options = item.options.enumerated().map { j, o in "\(j + 1) \(o.0)" + (hints && !shown(o.1).isEmpty ? " (\(shown(o.1)))" : "") }
            let keep = "0 " + item.heard
            let list = parts.contains("termfirst") ? options + [keep] : [keep] + options
            return "\(i + 1). " + quoted(item.heard) + (hints && !item.note.isEmpty ? " (\(item.note))" : "") + ": " + list.joined(separator: ", ")
        }.joined(separator: "\n")
    }

    static func user(_ text: String, _ list: [Item], app: DecisionApp?, before: String = "", notes: [String] = []) -> String {
        let appLine = parts.contains("app") ? app.map { $0.line(description: parts.contains("desc")) + "\n" } ?? "" : ""
        let earlier = before.split(whereSeparator: \.isWhitespace).suffix(beforeWords).joined(separator: " ")
        let beforeLine = parts.contains("before") && !earlier.isEmpty ? "Before: " + earlier + "\n" : ""
        return appLine + beforeLine + TermNotes.line(notes) + "Text: " + text.replacingOccurrences(of: "\n", with: " ") + "\n" + items(list)
    }

    /// The Before line's length: the last this many words of the earlier sentences.
    static let beforeWords = ProcessInfo.processInfo.environment["OPERATOR_DECISION_BEFORE_WORDS"].flatMap(Int.init) ?? 60

    /// The forced text before item `index`'s digit: "1: ", then "\n2: ".
    static func answerPrefix(_ index: Int) -> String { (index == 0 ? "" : "\n") + "\(index + 1): " }

    static func answer(_ answers: [Int]) -> String {
        answers.enumerated().map { answerPrefix($0) + String($1) }.joined()
    }

    static func fixedPrefix() -> [CleanupPrompt.Piece] {
        var pieces: [CleanupPrompt.Piece] = [.start, .text("system\n" + system), .end, .text("\n")]
        for example in examples {
            pieces += [.start, .text("user\n" + user(example.text, example.items, app: example.app, before: example.before, notes: example.notes)), .end, .text("\n"),
                       .start, .text("assistant\n"), .token("<think>"), .text("\n\n"), .token("</think>"), .text("\n\n" + answer(example.answers)),
                       .end, .text("\n")]
        }
        pieces += [.start, .text("user\n")]
        return pieces
    }

    /// The user turn's end and the assistant header with Qwen3.5's empty think block; the answer's
    /// forced parts follow (`answerPrefix`).
    static func part(_ text: String, _ proposals: [Proposal], app: DecisionApp? = nil, before: String = "") -> [CleanupPrompt.Piece] {
        let list: [Item] = proposals.map { p in
            (p.heard + p.suffix, p.note, p.options.enumerated().map { ($1, $0 < p.hints.count ? p.hints[$0] : "") })
        }
        var notes: [String] = []
        for meaning in proposals.flatMap(\.meanings) where !notes.contains(meaning) { notes.append(meaning) }
        return [.text(user(text, list, app: app, before: before, notes: notes)), .end, .text("\n"), .start, .text("assistant\n"),
                .token("<think>"), .text("\n\n"), .token("</think>"), .text("\n\n")]
    }
}

enum TermDecision {
    /// Spans per sentence and terms per span (the answer is one digit).
    static let maxItems = 5
    static let maxOptions = 3

    /// A word for repeat checks: lowercase letters and digits.
    private static func key(_ word: String) -> String { word.lowercased().filter { $0.isLetter || $0.isNumber } }

    /// The proposals for `text`, in text order. `index`: the Dictionary words for this app (never
    /// screen-context words); `termFix`: the Dictionary words for the term fix's matches, nil when it
    /// is off. Every option is a Dictionary term as written there; a span written exactly as a term
    /// is never proposed.
    static func proposals(_ text: String, index: TermShortlist.Index, termFix: [String]?, isCommon: (String) -> Bool,
                          isVeryCommon: ((String) -> Bool)? = nil, app: DecisionApp? = nil,
                          notes: [TermNotes.Entry] = []) -> [Proposal] {
        var spans = TermShortlist.spans(text, index: index, isCommon: isCommon, isVeryCommon: isVeryCommon, relaxed: true)
        if let termFix {
            let words = TermFix.words(text)
            for match in TermFix.matches(text, dictionary: termFix, isCommon: isCommon, isVeryCommon: isVeryCommon) {
                guard let start = words.firstIndex(where: { $0.range.lowerBound == match.range.lowerBound }),
                      let last = words.firstIndex(where: { $0.range.upperBound == match.range.upperBound }) else { continue }
                let suffix = match.replacement.hasSuffix("'s") || match.replacement.hasSuffix("’s") ? String(match.replacement.suffix(2)) : ""
                let heard = String(text[match.range].dropLast(suffix.count))
                let term = match.change.term
                // Ranked like the shortlist's candidates (sounds, then spelling), so a longer span
                // that is closer wins ("D3 code" ≈ T3 Code over "D3" ≈ T3).
                let a = TermFix.letters(heard), b = TermFix.letters(term)
                var candidate = TermShortlist.Candidate(heard: heard, term: term, distance: TermFix.distance(TermFix.skeleton(a), TermFix.skeleton(b)),
                                                        similarity: TermFix.similarity(a, b), same: a == b, termFix: true)
                if let i = spans.firstIndex(where: { $0.start == start && $0.end == last + 1 }) {
                    // The same span: the term fix's term first.
                    candidate.same = candidate.same || spans[i].candidates.contains { $0.term == term && $0.same }
                    let others = spans[i].candidates.filter { $0.term != term }
                    spans[i] = TermShortlist.SpanMatch(start: start, end: last + 1, range: spans[i].range, heard: spans[i].heard, suffix: spans[i].suffix,
                                                       candidates: [candidate] + others)
                } else {
                    spans.append(TermShortlist.SpanMatch(start: start, end: last + 1, range: match.range, heard: heard, suffix: suffix,
                                                         candidates: [candidate]))
                }
            }
        }
        // Sounds-like variants (Text/TermNotes.swift): closest of all, so they win any overlap; the
        // term goes first on a span the matchers also found.
        var variantSpans = Set<String>()
        for match in TermNotes.matches(text, notes) {
            variantSpans.insert("\(match.start):\(match.end)")
            let candidate = TermShortlist.Candidate(heard: match.heard, term: match.term, distance: -1, similarity: 1)
            if let i = spans.firstIndex(where: { $0.start == match.start && $0.end == match.end }) {
                let others = spans[i].candidates.filter { $0.term != match.term }
                spans[i] = TermShortlist.SpanMatch(start: match.start, end: match.end, range: spans[i].range, heard: spans[i].heard,
                                                   suffix: spans[i].suffix, candidates: [candidate] + others)
            } else {
                spans.append(TermShortlist.SpanMatch(start: match.start, end: match.end, range: match.range.lowerBound..<text.index(match.range.upperBound, offsetBy: match.suffix.count),
                                                     heard: match.heard, suffix: match.suffix, candidates: [candidate]))
            }
        }
        // Only Dictionary terms, in their exact spelling, and never for words already written as one
        // ("Operator" became "Droinat", a screen word).
        let dictionary = Set(index.entries.map(\.text) + (termFix ?? []) + notes.map(\.term))
        spans = spans.compactMap { span in
            guard !dictionary.contains(span.heard) else { return nil }
            let candidates = span.candidates.filter { dictionary.contains($0.term) }
            return candidates.isEmpty ? nil : TermShortlist.SpanMatch(start: span.start, end: span.end, range: span.range, heard: span.heard,
                                                                      suffix: span.suffix, candidates: candidates)
        }
        let chosen = TermShortlist.select(spans, limit: maxItems, distinct: false)
        var out = chosen.map { span -> Proposal in
            var picked: [TermShortlist.Candidate] = []
            for c in span.candidates where !picked.contains(where: { $0.term == c.term }) && picked.count < maxOptions { picked.append(c) }
            let range = span.range.lowerBound..<text.index(span.range.upperBound, offsetBy: -span.suffix.count, limitedBy: span.range.lowerBound)!
            var proposal = Proposal(range: range, heard: span.heard, suffix: span.suffix, options: picked.map { $0.term + span.suffix }, kind: .term)
            // Evidence: the heard words are a Dictionary word themselves, or not a word at all.
            let written = index.exact[String(TermFix.letters(span.heard))].map { index.entries[$0].text == span.heard } ?? false
            let words = span.heard.split(separator: " ").map(String.init)
            let nonWord = !written && !words.contains(where: isCommon) && !picked.contains(where: \.same)
            proposal.note = written ? "also in the Dictionary" : nonWord ? "not a word" : ""
            // A variant is a cue to look closer, never a default replacement.
            // Only an exact consonant-skeleton match (`distance == 0`) is strong enough to replace
            // by default; weaker 1-consonant-off matches (like "modal" ≈ "Mealou") stay hints so the
            // model weighs them with the sentence and the term's Note.
            proposal.variant = variantSpans.contains("\(span.start):\(span.end)")
            proposal.strong = !proposal.variant && nonWord && picked.count == 1 && !picked[0].same && picked[0].distance == 0
            proposal.meanings = picked.compactMap { TermNotes.meaning($0.term, notes) }
            proposal.hints = picked.map { c in
                var hint = c.distance < 0 ? "a known mishearing of it" : c.same ? "same word, Dictionary spelling"
                    : c.term.contains(where: \.isNumber) ? "sounds alike, with digit" : "sounds alike"
                if nonWord && picked.count == 1 && !c.same && c.distance >= 0 { hint += "; strong suggestion" }
                if let app, app.terms.contains(c.term.lowercased()) { hint += "; a word for " + app.name }
                return hint
            }
            return proposal
        }
        // Repeated words ("the the", "I, I"): keep, or drop the second.
        let words = TermFix.words(text)
        for (a, b) in zip(words, words.dropFirst()) where out.count < maxItems {
            guard !key(a.text).isEmpty, key(a.text) == key(b.text),
                  text[a.range.upperBound..<b.range.lowerBound].allSatisfy({ $0 == " " || $0 == "," }),
                  !out.contains(where: { $0.range.overlaps(a.range.lowerBound..<b.range.upperBound) }) else { continue }
            out.append(Proposal(range: a.range.lowerBound..<b.range.upperBound, heard: String(text[a.range.lowerBound..<b.range.upperBound]),
                                suffix: "", options: [a.text], kind: .repeat, hints: ["repeated word"]))
        }
        return out.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    /// `text` with every `strong` proposal's term in place of its heard words, and the proposals
    /// for that text: the others as they were (ranges moved), the strong ones asked the other way
    /// round (`heard`: the term; `options`: the heard words; `replaced`: the heard words), so 0 keeps
    /// the term and 1 goes back.
    /// `text` with each proposal's choice in place (0 keeps the heard words, n takes option n), and
    /// the replacements made, "heard → term" (Sentence rewrite's variant check).
    static func settle(_ text: String, _ proposals: [Proposal], _ choices: [Int]) -> (text: String, applied: [CleanupGuard.Applied]) {
        var out = ""
        var cursor = text.startIndex
        var applied: [CleanupGuard.Applied] = []
        for (p, choice) in zip(proposals, choices).sorted(by: { $0.0.range.lowerBound < $1.0.range.lowerBound }) {
            guard p.range.lowerBound >= cursor, choice > 0, choice <= p.options.count else { continue }
            out += text[cursor..<p.range.lowerBound] + p.options[choice - 1]
            applied.append(CleanupGuard.Applied(heard: p.heard + p.suffix, chosen: p.options[choice - 1]))
            cursor = text.index(p.range.upperBound, offsetBy: p.suffix.count)
        }
        return (out + text[cursor...], applied)
    }

    static func replaceStrong(_ text: String, _ proposals: [Proposal]) -> (text: String, proposals: [Proposal]) {
        guard proposals.contains(where: \.strong) else { return (text, proposals) }
        var out = ""
        var cursor = text.startIndex
        // Each proposal's span in `out`, as character offsets (the range, then the suffix).
        var spans: [(start: Int, length: Int, proposal: Proposal)] = []
        for p in proposals.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
            guard p.range.lowerBound >= cursor else { continue }
            out += text[cursor..<p.range.lowerBound]
            let start = out.count
            if p.strong {
                let term = String(p.options[0].dropLast(p.suffix.count))
                out += term + p.suffix
                var reversed = Proposal(range: p.range, heard: term, suffix: p.suffix, options: [p.heard + p.suffix], kind: .term)
                reversed.replaced = p.heard
                reversed.meanings = p.meanings
                spans.append((start, term.count, reversed))
            } else {
                out += text[p.range] + p.suffix
                spans.append((start, p.heard.count, p))
            }
            cursor = text.index(p.range.upperBound, offsetBy: p.suffix.count)
        }
        out += text[cursor...]
        let moved = spans.map { span -> Proposal in
            let lower = out.index(out.startIndex, offsetBy: span.start)
            let p = span.proposal
            var q = Proposal(range: lower..<out.index(lower, offsetBy: span.length), heard: p.heard, suffix: p.suffix, options: p.options, kind: p.kind,
                             hints: p.hints, note: p.note)
            q.replaced = p.replaced
            q.variant = p.variant
            q.meanings = p.meanings
            return q
        }
        return (out, moved)
    }

    /// The choice from an item's option probabilities (index 0: keep): the likeliest term when its
    /// probability reaches `threshold`, else keep.
    /// The threshold for `proposal`: `DecisionPrompt.backThreshold` to go back from a term replaced
    /// by default, else `DecisionPrompt.threshold`.
    static func threshold(_ proposal: Proposal) -> Double {
        proposal.replaced != nil ? DecisionPrompt.backThreshold : proposal.variant ? DecisionPrompt.variantThreshold : DecisionPrompt.threshold
    }

    static func choose(_ p: [Double], threshold: Double) -> Int {
        guard let term = p.indices.dropFirst().max(by: { p[$0] < p[$1] }), p[term] >= threshold else { return 0 }
        return term
    }

    /// `text` with the chosen options (`choices[i]`: 0 keeps proposal i, n takes option n), and
    /// the decisions. Out-of-range choices keep.
    static func apply(_ text: String, _ proposals: [Proposal], choices: [Int]) -> (text: String, decisions: [Decision]) {
        var out = text
        var decisions: [Decision] = []
        var changes: [String?] = []
        for (p, c) in zip(proposals, choices) {
            let chosen = c > 0 && c <= p.options.count ? p.options[c - 1] : nil
            changes.append(chosen)
            // Replaced by default: told as heard → term, kept when Qwen went back.
            if let heard = p.replaced {
                decisions.append(Decision(heard: heard + p.suffix, options: [p.heard + p.suffix], chosen: chosen == nil ? p.heard + p.suffix : nil))
            } else {
                decisions.append(Decision(heard: p.heard + p.suffix, options: p.options, chosen: chosen))
            }
        }
        for (p, change) in zip(proposals, changes).reversed() {
            guard let chosen = change else { continue }
            // The possessive is part of the option; the range ends before it.
            out.replaceSubrange(p.range.lowerBound..<text.index(p.range.upperBound, offsetBy: p.suffix.count), with: chosen)
        }
        return (out, decisions)
    }
}
