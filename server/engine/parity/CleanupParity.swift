import Foundation

// The Mac's dictation text pipeline on text, with Qwen's replies replayed (server/engine/parity/).
// Compiled with mac/whisper/Sources/OperatorWhisper/Text/*.swift and UnitSymbols.swift by run.sh; no
// model, no MLX, no app build. Mirrors Worker.swift's live-window path with Operator's defaults:
// Sentence rewrite on, Dictionary decisions with `decisionContext` (the Mac app sends it), the term fix
// on, the profanity filter off (a case may turn it on), Abbreviate units and Spoken punctuation on (a case may turn them off), no screen context and no app (as on the phone).
//
// Input: JSON lines {id, text, language, dictionary, dictionaryDetails?, before?, rewrites?, decisions?}.
// `rewrites` maps a rewrite's model input to Qwen's reply (null: no reply); a missing input gets
// the input back. `decisions` maps a decision's text to each item's probabilities (keep, options…);
// missing: keep. Output: JSON lines {id, text, calls}; `calls` holds each prompt's user text.

final class Replay: CleanupModel {
    var rewrites: [String: Any] = [:]
    var decisions: [String: Any] = [:]
    var calls: [[String: Any]] = []
    var decidesVariants: Bool { true }
    var profanity = false
    var filtersProfanity: Bool { profanity }

    func complete(_ text: String, reference: String, before: String, alternatives: [Alternative], deadline: TimeInterval) -> String? {
        var user = ""
        if case .text(let s) = CleanupPrompt.part(text, before: before, alternatives: alternatives)[0] { user = s }
        calls.append(["kind": "rewrite", "reference": reference, "user": user])
        guard let reply = rewrites[text] else { return text }
        return reply as? String
    }

    func decide(_ text: String, proposals: [Proposal], app: DecisionApp?, before: String) -> [Int]? {
        var user = ""
        if case .text(let s) = DecisionPrompt.part(text, proposals, app: app, before: before)[0] { user = s }
        calls.append(["kind": "decide", "user": user])
        let recorded = decisions[text] as? [[Double]]
        let probabilities = proposals.enumerated().map { i, p -> [Double] in
            if let recorded, i < recorded.count { return recorded[i] }
            return [1] + Array(repeating: 0, count: p.options.count)
        }
        let choices = probabilities.map { TermDecision.choose($0, threshold: DecisionPrompt.threshold) }
        return DecisionSelection.server(proposals: proposals, choices: choices, probabilities: probabilities)
    }
}

let resources = URL(fileURLWithPath: CommandLine.arguments[1])
_ = DecisionPrompt.useContext(true)
let rules = try CleanupRules(contentsOf: resources.appendingPathComponent("cleanup_rules.json"))
let vocabulary = try Vocabulary(vendor: resources.appendingPathComponent("vendor"))
let isCommon: (String) -> Bool = { vocabulary.isCommonWord($0, language: "en") || vocabulary.isCommonWord($0, language: "nl") }
let isVeryCommon: (String) -> Bool = { vocabulary.isVeryCommonWord($0, language: "en") || vocabulary.isVeryCommonWord($0, language: "nl") }

while let line = readLine(strippingNewline: true) {
    guard let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
    let model = Replay()
    model.rewrites = request["rewrites"] as? [String: Any] ?? [:]
    model.decisions = request["decisions"] as? [String: Any] ?? [:]
    model.profanity = request["profanityFilter"] as? Bool == true
    let language = request["language"] as? String ?? "en"
    // Worker.dictionaryWords and cleanupReference (Dictionary only: no screen words on the phone).
    let dictionary = (try? Vocabulary.normalizeWords(request["dictionary"] ?? [Any](), limit: 300))?.map { String($0) } ?? []
    let terms = CleanupPrompt.referenceTerms(dictionary, limit: CleanupPrompt.maxDictionaryTerms)
    let processor = PostProcessor(model: model, rules: rules, terms: terms, dictionary: dictionary)
    processor.termFix = dictionary
    processor.notes = TermNotes.parse(request["dictionaryDetails"], dictionary: dictionary)
    processor.common = (isCommon, isVeryCommon)
    // SentenceWindow's settle per sentence, then Worker's finish (live-window path).
    let text = request["text"] as? String ?? ""
    let sentences = Sentences.split(WhisperOutput.collapseLoops(text)).map { Py.strip($0) }
    var context: [String] = (request["before"] as? String).map { $0.isEmpty ? [] : [$0] } ?? []
    var parts: [PostOutcome] = []
    for sentence in sentences {
        let cleaned = Py.strip(Cleanup.cleanTranscript(sentence, language: language, rules: rules))
        let outcome = processor.run(cleaned, language: language, before: context.joined(separator: " "))
        parts.append(outcome)
        context.append(outcome.text)
    }
    var result = Py.strip(Cleanup.cleanTranscript(Py.strip(Cleanup.cleanTranscript(Sentences.join(sentences), language: language, rules: rules)),
                                                  language: language, rules: rules))
    if !parts.isEmpty { _ = PostProcessor.finish(&result, parts: parts, earlier: 0, joined: true) }
    // Worker: the profanity filter over the whole text after the layout pass; then units (the coordinator).
    if model.profanity { result = ProfanityFilter.clean(result, language: language, terms: dictionary + terms) }
    let units = request["abbreviateUnits"] as? Bool ?? true
    let punctuation = request["spokenPunctuation"] as? Bool ?? true
    let final = units || punctuation ? UnitSymbols.format(result, units: units, spokenPunctuation: punctuation) : result
    let out: [String: Any] = ["id": request["id"] ?? NSNull(), "text": final, "calls": model.calls]
    let data = try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes])
    print(String(decoding: data, as: UTF8.self))
}
