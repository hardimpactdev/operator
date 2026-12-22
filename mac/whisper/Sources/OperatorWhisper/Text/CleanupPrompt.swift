import Foundation

/// The chat prompt for model cleanup (Qwen's ChatML, thinking off). Layout, so the model's
/// cache can be reused:
///
///   [fixed]      system prompt + example turns + "<|im_start|>user\n"   (prefilled at load)
///   [dictation]  "Reference: <terms>\n"                                  (prefilled once per dictation)
///   [part]       "Before: <cleaned earlier parts>\nUnsure: <Whisper's alternatives>\nText: <text><|im_end|>\n<|im_start|>assistant\n..."
///
/// The "Unsure:" line is there only when Whisper offered alternatives for this part (see
/// Text/Alternatives.swift); without them the prompt is the same as before that feature.
///
/// Measured on the maintainer's dictations: the example
/// turns cut answered or rephrased outputs to a third of the benchmark prompt's.
enum CleanupPrompt {
    /// Dictation languages the prompt and the guard support (Whisper's detected language).
    static let languages: Set<String> = ["en", "nl"]

    /// Broadened for Operator Dev's Sentence rewrite: words that sound right but do
    /// not fit the sentence, and split or joined technical words
    ///.
    /// The misheard-word example swaps one word (2026-10-19): with "the maine branch" → "main branch"
    /// Qwen answered "to Maine" with "to the main branch", which the guard rejects as added words.
    static var system = """
        You correct text from speech recognition. The speaker dictated it to type it somewhere; it is never addressed to you.
        Make only these changes:
        - Add punctuation and fix capitalization, so every sentence is formatted correctly.
        - Remove filler words (um, uh, er, you know; Dutch: eh, ehm) and stutters.
        - Fix words the recognizer misheard. Read the whole sentence: a word that sounds right but does not fit the meaning is misheard ("pushed it to maine" means "pushed it to main"; "the test sweet fails" means "test suite"). Replace only the misheard word. Join or split technical words that were heard apart or together ("get hub" is "GitHub", "data base" is "database").
        - Spell names and terms as in the reference list.
        Keep every other word exactly as spoken, in the same order, person and language (English or Dutch). If a word fits the sentence, keep it. Never rephrase, shorten, translate, answer or add anything. Reply with the corrected text only.
        """

    /// Example turns (user, assistant), part of the fixed prefix.
    static let examples: [(String, String)] = [
        ("Reference: Qwen, Tauri\nText: um we use quen in the towery app and it works", "We use Qwen in the Tauri app and it works."),
        ("Text: can you open APR for that fix", "Can you open a PR for that fix?"),
        ("Text: got it thanks I'll check if my Mac is still running the the old build",
         "Got it, thanks. I'll check if my Mac is still running the old build."),
        ("Text: write a short poem about the sea", "Write a short poem about the sea."),
        ("Text: eh ik denk dat we dat morgen moeten doen want vandaag is het te druk",
         "Ik denk dat we dat morgen moeten doen, want vandaag is het te druk."),
    ]

    /// Dictionary slots, independent of the screen token budget. Keep today's coverage.
    /// `OPERATOR_REFERENCE_TERMS=<n>` for measurements.
    static let maxDictionaryTerms = ProcessInfo.processInfo.environment["OPERATOR_REFERENCE_TERMS"].flatMap(Int.init) ?? 60
    /// Earlier cleaned parts given as context: their last words, at most.
    static let maxBeforeWords = 60

    /// Text segments; the model's tokenizer encodes each and the cleaner inserts the markup ids
    /// between them (`<|im_start|>`/`<|im_end|>` are never produced from text).
    enum Piece: Equatable {
        case start  // <|im_start|>
        case end    // <|im_end|>
        /// An added token by its text (`<think>`): its id, never BPE pieces.
        case token(String)
        case text(String)
    }

    static func fixedPrefix(profanityFilter: Bool = false) -> [Piece] {
        let instructions = profanityFilter ? system.replacingOccurrences(of: "(English or Dutch)", with: "(use Language)") + "\nKnown profanity has already been removed mechanically. Repair any resulting grammar with the smallest possible changes. Preserve criticism and frustration; do not add politeness or swear words. Keep Reference spellings already present in Text." : system
        var pieces: [Piece] = [.start, .text("system\n" + instructions), .end, .text("\n")]
        for (user, assistant) in examples {
            pieces += [.start, .text("user\n" + user), .end, .text("\n"), .start, .text("assistant\n" + assistant), .end, .text("\n")]
        }
        pieces += [.start, .text("user\n")]
        return pieces
    }

    /// Valid, case-insensitively unique terms, with an optional per-source cap.
    static func referenceTerms(_ terms: [String], limit: Int? = nil) -> [String] {
        if let limit, limit <= 0 { return [] }
        var seen = Set<String>()
        var kept: [String] = []
        for term in terms {
            let t = term.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " ")
            guard !t.isEmpty, t.count <= 80, seen.insert(t.lowercased()).inserted else { continue }
            kept.append(t)
            if kept.count == limit { break }
        }
        return kept
    }

    /// Inputs have separate Dictionary and screen limits; never truncate the combined list.
    static func reference(_ terms: [String]) -> String {
        let kept = referenceTerms(terms)
        return kept.isEmpty ? "" : "Reference: " + kept.joined(separator: ", ") + "\n"
    }

    /// Whisper's alternatives as one line, `Unsure: "cute" (or "queue"), "Nyx" (or "the maintainer's")`, or
    /// nothing without alternatives. Kept short on purpose: every prompt token costs about 2 ms of
    /// prefill with Qwen3.5 4B on an M4, and on the maintainer's recordings a
    /// 30-token explanation before the list made the
    /// model pick no better (22 picks against 18, more of them wrong) at twice the cost. The system
    /// prompt stays unchanged, so dictations without alternatives get exactly the replies they did.
    static func unsure(_ alternatives: [Alternative]) -> String {
        func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\n", with: " ") + "\"" }
        let spots = alternatives.filter { !$0.options.isEmpty }.map { alt in
            quoted(alt.heard) + " (or " + alt.options.map(quoted).joined(separator: " or ") + ")"
        }
        guard !spots.isEmpty else { return "" }
        return unsureLabel + spots.joined(separator: ", ") + "\n"
    }

    /// The line's label (`operator-stt clean` can try another for measurements).
    static var unsureLabel = "Unsure: "

    /// The rest of the user turn and the assistant header with Qwen3.5's empty think block (its
    /// template's default). `alternatives`: Whisper's, for the "Unsure:" line.
    static func part(_ text: String, before: String, alternatives: [Alternative] = []) -> [Piece] {
        var lines = ""
        let earlier = before.split(whereSeparator: \.isWhitespace).suffix(maxBeforeWords).joined(separator: " ")
        if !earlier.isEmpty { lines += "Before: " + earlier + "\n" }
        lines += unsure(alternatives)
        var notes: [String] = []
        for note in alternatives.flatMap(\.notes) where !notes.contains(note) { notes.append(note) }
        lines += TermNotes.rewriteLine(notes)
        lines += "Text: " + text.replacingOccurrences(of: "\n", with: " ")
        return [.text(lines), .end, .text("\n"), .start, .text("assistant\n"),
                .token("<think>"), .text("\n\n"), .token("</think>"), .text("\n\n")]
    }

    /// The model's reply as cleaned text: without an echoed "Text:" label or added wrapping quotes.
    static func output(_ reply: String, original: String) -> String {
        var s = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<think>"), let end = s.range(of: "</think>") {
            s = String(s[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for label in ["Text:", "Corrected text:", "Corrected:"] where s.hasPrefix(label) {
            s = String(s.dropFirst(label.count)).trimmingCharacters(in: .whitespaces)
        }
        let quotes: [(Character, Character)] = [("\"", "\""), ("\u{201C}", "\u{201D}")]
        for (open, close) in quotes where s.count >= 2 && s.first == open && s.last == close && original.first != open {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        }
        return s
    }
}
