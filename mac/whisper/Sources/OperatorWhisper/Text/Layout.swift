import Foundation

/// Operator Dev's layout pass: a second prompt on the same Qwen lays out the
/// rewritten sentences as they arrive, in paragraphs and lists. It reads the frozen text before
/// (Done, read-only) and gets the open block (the current paragraph or list, Open) with the new
/// sentences (New); it replies with Open and New laid out again. It may only break lines, mark
/// list items with "- ", add colons and drop the language's "and"/"or" right before a list's last
/// item: `Layout.sameWords` checks that, else the sentences are appended as they are. Paragraphs before the open one
/// freeze and are never sent again, so a call handles a few sentences, never the whole text.
/// The model sees the next sentence before a block freezes: an announced list gets its intro
/// line, and a list ends when a sentence is no longer an item.
enum LayoutPrompt {
    static let system = """
        You lay out text that someone dictated. You get the finished text before it (Done, read-only), the open part (Open) and new sentences (New).
        Reply with Open and New laid out, nothing else. Keep every word in its order. You may only:
        - put list items on their own lines starting with "- ", when the speaker announces a list or names three or more items one after another; the words that introduce the items stay on the line before them, ending with ":";
        - separate paragraphs with an empty line, when the topic changes or a list ends;
        - drop "and" or "or" before the last list item.
        A sentence that says more about a list item stays on that item's line. Text that is not a list stays as it is, in one paragraph. If New starts a new paragraph after Done, begin your reply with an empty line.
        """

    /// Example turns (user, assistant), part of the fixed prefix.
    static let examples: [(String, String)] = [
        ("Open:\nNew: So let's see how this works. I'll give you a short shopping list.",
         "So let's see how this works. I'll give you a short shopping list."),
        ("Open:\nSo let's see how this works. I'll give you a short shopping list.\nNew: So, I want two pears, five plums, and a melon.",
         "So let's see how this works. I'll give you a short shopping list. So, I want:\n- two pears\n- five plums\n- a melon"),
        ("Open:\nBefore the release we still need to do three things.\nNew: First, update the changelog.",
         "Before the release we still need to do three things:\n- First, update the changelog."),
        ("Open:\nBefore the release we still need to do three things:\n- First, update the changelog.\nNew: Then bump the version.",
         "Before the release we still need to do three things:\n- First, update the changelog.\n- Then bump the version."),
        ("Open:\nHere's my list:\n- milk\n- eggs\nNew: That's it.",
         "Here's my list:\n- milk\n- eggs\n\nThat's it."),
        ("Open:\nWe had a nice weekend.\nNew: I like apples, pears and plums, but not bananas.",
         "We had a nice weekend. I like apples, pears and plums, but not bananas."),
        ("Open:\nI want to talk about two things:\n- The first one is the server.\nNew: It now runs on the GPU.",
         "I want to talk about two things:\n- The first one is the server. It now runs on the GPU."),
        ("Done: The build passes on CI now.\nOpen:\nNew: On another note, the meeting tomorrow moved to ten.",
         "\nOn another note, the meeting tomorrow moved to ten."),
        ("Open:\nWe moeten nog drie dingen doen.\nNew: Eerst de changelog bijwerken. Dan de versie ophogen.",
         "We moeten nog drie dingen doen:\n- Eerst de changelog bijwerken.\n- Dan de versie ophogen."),
    ]

    /// Done's last words (with its line breaks).
    static let doneWords = 40

    static func fixedPrefix() -> [CleanupPrompt.Piece] {
        var pieces: [CleanupPrompt.Piece] = [.start, .text("system\n" + system), .end, .text("\n")]
        for (user, assistant) in examples {
            pieces += [.start, .text("user\n" + user), .end, .text("\n"), .start, .text("assistant\n" + assistant), .end, .text("\n")]
        }
        pieces += [.start, .text("user\n")]
        return pieces
    }

    /// The user turn after the fixed prefix, and the assistant header with an empty think block.
    static func part(done: String, open: String, new: String) -> [CleanupPrompt.Piece] {
        var lines = ""
        let recent = Layout.lastWords(done, LayoutPrompt.doneWords)
        if !recent.isEmpty { lines += "Done: " + recent + "\n" }
        lines += "Open:\n" + (open.isEmpty ? "" : open + "\n")
        lines += "New: " + new.replacingOccurrences(of: "\n", with: " ")
        return [.text(lines), .end, .text("\n"), .start, .text("assistant\n"),
                .token("<think>"), .text("\n\n"), .token("</think>"), .text("\n\n")]
    }
}

enum Layout {
    /// The conjunctions a laid-out list may drop before its last item, by the dictation's language.
    static let conjunctions: [String: Set<String>] = ["en": ["and", "or"], "nl": ["en", "of"]]

    /// The conjunctions of `language` ("en", "nl", or a tag such as "nl-NL"); every language's
    /// when it is unknown.
    static func conjunctions(_ language: String?) -> Set<String> {
        let code = language.flatMap { $0.split(separator: "-").first }.map { $0.lowercased() } ?? ""
        return conjunctions[code] ?? conjunctions.values.reduce(into: Set<String>()) { $0.formUnion($1) }
    }

    /// The word indexes of `output` at which a list's last item starts: the only places a
    /// conjunction may have been dropped before.
    static func lastItemStarts(_ output: String) -> Set<Int> {
        let lines = output.components(separatedBy: "\n")
        var starts = Set<Int>()
        var index = 0
        for (i, line) in lines.enumerated() {
            if line.hasPrefix("- ") {
                let following = lines[(i + 1)...].first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
                if !following.hasPrefix("- ") { starts.insert(index) }
            }
            index += words(line).count
        }
        return starts
    }

    /// `token` as the guard compares it: lowercased, without diacritics, with a straight
    /// apostrophe, and without the punctuation at its ends. Its inner punctuation stays, so "1.5"
    /// is not "15" and "re-sign" is not "resign".
    static func normal(_ token: Substring) -> String {
        var s = Substring(token.replacingOccurrences(of: "’", with: "'").folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil))
        while let first = s.first, !(first.isLetter || first.isNumber) { s.removeFirst() }
        while let last = s.last, !(last.isLetter || last.isNumber) { s.removeLast() }
        return String(s)
    }

    /// The words of `text` without layout and the punctuation around them (list markers
    /// dropped), as `normal` has them.
    static func words(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map(normal).filter { !$0.isEmpty }
    }

    /// Whether `output` has the words of `input` in order; a conjunction of `language` may be
    /// missing right before a list's last item, nowhere else.
    static func sameWords(input: String, output: String, language: String? = nil) -> Bool {
        let a = words(input), b = words(output)
        let allowed = conjunctions(language), starts = lastItemStarts(output)
        var j = 0
        for word in a {
            if j < b.count, b[j] == word { j += 1; continue }
            if allowed.contains(word), starts.contains(j) { continue }
            return false
        }
        return j == b.count
    }

    /// The reply laid out: whether it starts a paragraph after Done (a leading empty line), and
    /// its text with line breaks as given (labels the model echoed removed, spaces trimmed).
    static func parse(_ reply: String) -> (newParagraph: Bool, text: String)? {
        var s = reply
        if s.hasPrefix("<think>"), let end = s.range(of: "</think>") { s = String(s[end.upperBound...]) }
        let newParagraph = s.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("\n")
        var lines = s.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        for label in ["Open:", "New:"] {
            lines = lines.map { $0.hasPrefix(label) ? $0.dropFirst(label.count).trimmingCharacters(in: .whitespaces) : $0 }
        }
        // Empty lines only between paragraphs, one at a time, never between two list items (the
        // list goes on); text after a list item that is not an item starts a paragraph.
        var kept: [String] = []
        for line in lines {
            if line.isEmpty { if let last = kept.last, !last.isEmpty { kept.append("") }; continue }
            if line.hasPrefix("- "), kept.last == "", kept.dropLast().last?.hasPrefix("- ") == true { kept.removeLast() }
            if !line.hasPrefix("- "), kept.last?.hasPrefix("- ") == true { kept.append("") }
            kept.append(line)
        }
        while kept.last == "" { kept.removeLast() }
        let text = kept.joined(separator: "\n")
        return text.isEmpty ? nil : (newParagraph, text)
    }

    /// `frozen` then `next`: a new paragraph, a list line, or the same paragraph.
    static func join(_ frozen: String, endsParagraph: Bool, _ next: String) -> String {
        if frozen.isEmpty { return next }
        if next.isEmpty { return frozen }
        if endsParagraph { return frozen + "\n\n" + next }
        if next.hasPrefix("- ") { return frozen + "\n" + next }
        return frozen + " " + next
    }

    /// The last `count` words of `text`, with its line breaks.
    static func lastWords(_ text: String, _ count: Int) -> String {
        var lines: [String] = []
        var taken = 0
        for line in text.components(separatedBy: "\n").reversed() {
            let words = line.split(whereSeparator: \.isWhitespace)
            if words.isEmpty {
                if !lines.isEmpty, lines.last != "" { lines.append("") }
                continue
            }
            // Words from the end, not counting a list marker.
            var kept: [Substring] = []
            for word in words.reversed() {
                if word != "-" {
                    guard taken < count else { break }
                    taken += 1
                }
                kept.insert(word, at: 0)
            }
            lines.append(kept.joined(separator: " "))
            if taken >= count { break }
        }
        return lines.reversed().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One dictation's layout so far.
struct LayoutState {
    /// Laid-out text that is never sent again, and whether it ends a paragraph (else the open
    /// block continues its last paragraph or list).
    var frozen = ""
    var frozenEndsParagraph = true
    /// The open block, laid out.
    var open = ""
    /// The dictation's language ("en", "nl"), for the conjunctions a list may drop; nil: any.
    var language: String?
    /// The sentences laid out so far, in order (the live window's finished sentences).
    var sentences: [String] = []
    var calls = 0
    var seconds = 0.0
    var rejected = 0

    /// An open block longer than this freezes (all of a paragraph, or a list but its last two
    /// lines), so a call never grows with the dictation.
    static let maxOpenWords = 150

    var text: String { Layout.join(frozen, endsParagraph: frozenEndsParagraph, open) }

    /// The layout model's reply for `new` (nil without one): accepted when it keeps the words,
    /// else `new` is appended as it is.
    mutating func apply(_ reply: String?, new: String) {
        let input = open.isEmpty ? new : open + " " + new
        guard let reply, let laid = Layout.parse(reply), Layout.sameWords(input: input, output: laid.text, language: language) else {
            if reply != nil { rejected += 1 }
            open = input
            freezeLong()
            return
        }
        if laid.newParagraph, open.isEmpty { frozenEndsParagraph = true }
        let paragraphs = laid.text.components(separatedBy: "\n\n")
        for paragraph in paragraphs.dropLast() {
            frozen = Layout.join(frozen, endsParagraph: frozenEndsParagraph, paragraph)
            frozenEndsParagraph = true
        }
        open = paragraphs.last ?? ""
        freezeLong()
    }

    private mutating func freezeLong() {
        guard Layout.words(open).count > LayoutState.maxOpenWords else { return }
        let lines = open.components(separatedBy: "\n")
        let keep = lines.contains(where: { $0.hasPrefix("- ") }) ? min(2, lines.count - 1) : 0
        frozen = Layout.join(frozen, endsParagraph: frozenEndsParagraph, lines.dropLast(keep).joined(separator: "\n"))
        frozenEndsParagraph = false
        open = lines.suffix(keep).joined(separator: "\n")
    }
}
