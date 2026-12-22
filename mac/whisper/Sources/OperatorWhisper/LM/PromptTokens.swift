import Foundation

/// Token ids of Operator's prompts from the cleanup model's tokenizer alone (no model weights):
/// supports both Qwen3.5 (ChatML + empty `<think>`) and Gemma 4 (`<bos><|turn>...<turn|>`).
final class PromptTokens {
    let tokenizer: any CleanupTokenizer
    /// Ids of the added tokens the prompt uses (Qwen `<think>`/`</think>`).
    let added: [String: Int]
    /// The digit tokens "0"…"9" (decisions' answers); fewer when the tokenizer splits one.
    let digits: [Int]
    let filtersProfanity: Bool

    static func isGemma4(directory: URL) -> Bool {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("config.json")),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = root["model_type"] as? String else { return false }
        return type == "gemma4" || type == "gemma4_text"
    }

    init(directory: URL, profanityFilter: Bool = false) throws {
        filtersProfanity = profanityFilter
        if PromptTokens.isGemma4(directory: directory) {
            tokenizer = try GemmaTokenizer(directory: directory)
            added = [:]
        } else {
            let qwen = try QwenTokenizer(directory: directory)
            tokenizer = qwen
            added = ["<think>": try qwen.token("<think>"), "</think>": try qwen.token("</think>")]
        }
        digits = (0...9).compactMap { [tokenizer] in
            let ids = tokenizer.encode(String($0))
            return ids.count == 1 ? ids[0] : nil
        }
    }

    func tokens(_ pieces: [CleanupPrompt.Piece], includeBOS: Bool = false) -> [Int] {
        var result: [Int] = []
        if includeBOS, let bos = tokenizer.bosToken { result.append(bos) }
        var afterStart = false
        var skipThinkNewlines = false
        for piece in pieces {
            switch piece {
            case .start:
                result.append(tokenizer.turnStart)
                afterStart = true
                skipThinkNewlines = false
            case .end:
                result.append(tokenizer.turnEnd)
                afterStart = false
                skipThinkNewlines = false
            case .token(let name):
                afterStart = false
                if !tokenizer.usesEmptyThink && (name == "<think>" || name == "</think>") {
                    skipThinkNewlines = true
                    continue
                }
                if let id = added[name] { result.append(id) }
            case .text(let s):
                if skipThinkNewlines && s.hasPrefix("\n\n") {
                    skipThinkNewlines = false
                    let rest = String(s.dropFirst(2))
                    if !rest.isEmpty { result += tokenizer.encode(rest) }
                    afterStart = false
                    continue
                }
                skipThinkNewlines = false
                if afterStart && s == "assistant\n" {
                    result += tokenizer.encode(tokenizer.assistantRole)
                } else {
                    result += tokenizer.encode(s)
                }
                afterStart = false
            }
        }
        return result
    }

    /// The special ids the decision prompt relies on, by name; the server checks them against its tokenizer.
    var special: [String: Int] {
        var names = ["<|im_start|>": tokenizer.turnStart, "<|im_end|>": tokenizer.turnEnd].merging(added) { $1 }
        for (digit, id) in digits.enumerated() { names[String(digit)] = id }
        return names
    }

    /// The decision prompt's fixed prefix (system prompt and examples).
    lazy var decisionPrefix: [Int] = tokens(DecisionPrompt.fixedPrefix(), includeBOS: true)

    /// The rewrite prompt's fixed prefix (Text/CleanupPrompt.swift).
    lazy var rewriteFixed: [Int] = tokens(CleanupPrompt.fixedPrefix(profanityFilter: filtersProfanity), includeBOS: true)

    /// One rewrite call as ids (Cleaner.complete): the prefix is the fixed prefix plus the
    /// dictation's "Reference:" line, so the server prefills it once per dictation; the input is
    /// the part (Before, Unsure and Text lines, the assistant header).
    func rewrite(_ text: String, reference: String, before: String, alternatives: [Alternative]) -> (prefix: [Int], input: [Int]) {
        let (refPrefix, langLine) = ProfanityFilter.splitReference(reference)
        let langTokens = langLine.isEmpty ? [] : tokenizer.encode(langLine)
        return (rewritePrefix(refPrefix), langTokens + tokens(CleanupPrompt.part(text, before: before, alternatives: alternatives)))
    }

    /// The layout pass's fixed prefix (Text/Layout.swift).
    lazy var layoutFixed: [Int] = tokens(LayoutPrompt.fixedPrefix(), includeBOS: true)

    /// The rewrite's prefix for a dictation's "Reference:" line.
    func rewritePrefix(_ reference: String) -> [Int] {
        rewriteFixed + (reference.isEmpty ? [] : tokenizer.encode(reference))
    }

    /// One decision call as ids (Cleaner.decide): the user turn, then per proposal the forced
    /// answer prefix ("1: ", "\n2: ") and the allowed digits 0…n.
    func decision(_ text: String, proposals: [Proposal], app: DecisionApp?, before: String = "") -> (input: [Int], items: [(forced: [Int], allowed: [Int])]) {
        let input = tokens(DecisionPrompt.part(text, proposals, app: app, before: before))
        let items = proposals.enumerated().map { i, proposal in
            (forced: tokenizer.encode(DecisionPrompt.answerPrefix(i)), allowed: Array(digits[0...min(proposal.options.count, 9)]))
        }
        return (input, items)
    }
}
