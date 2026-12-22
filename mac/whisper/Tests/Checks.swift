import Foundation
import Darwin
import Network

// whisper-checks: parity tests for operator-stt's text code (no MLX, no model).
//
//   whisper-checks <resources dir> <golden json> [tokenizer dir] [qwen35-4b=<dir>] [gemma4-e4b=<dir>]
//
// 1. The cases of the former Python worker's unit tests (test_cleanup.py with the vendored
//    SpeakoFlow conformance cases, test_vocabulary.py, test_speech_activity.py,
//    test_whisper_output.py, test_pause_transcription.py), ported.
// 2. Golden checks: the Python worker's own outputs on generated inputs, frozen in
//    Tests/Fixtures/python-golden.json.gz before Python was removed. Identical results required.
//    Audio inputs are rebuilt here from the fixture's parameters (see Portable) and checked
//    against the fixture's checksums. The tokenizer sections need the cached model folder.
// Built by scripts/test-whisper.sh with swiftc from Sources/OperatorWhisper/Text.

@main
struct Checks {
    nonisolated(unsafe) static var failures = 0
    nonisolated(unsafe) static var checks = 0
    nonisolated(unsafe) static var section = ""

    static func expect(_ ok: Bool, _ detail: @autoclosure () -> String) {
        checks += 1
        if !ok {
            failures += 1
            if failures <= 60 { print("FAIL [\(section)] \(detail())") }
        }
    }

    static func equal<T: Equatable>(_ got: T, _ want: T, _ what: @autoclosure () -> String = "") {
        expect(got == want, "\(what()) got \(String(reflecting: got)) want \(String(reflecting: want))")
    }

    static func residencyTests() throws {
        let residency = SpeechResidency()
        var prepared: [String] = [], loaded: [String] = [], released: [String] = []
        func configure(_ detector: String, voiceCommands: Bool = false, needsPrints: Bool = false) throws {
            try residency.configure(model: SpeechRouting.cohere, detector: detector, voiceCommands: voiceCommands, needsPrints: needsPrints,
                prepare: { prepared.append($0) }, load: { loaded.append($0) }, unload: { released.append($0) })
        }
        // Fresh installs have no prints. Setup must cache everything the first take can need.
        for language in ["en", "auto"] {
            for commands in [false, true] {
                let models = SpeechResidency()
                var downloads: [String] = [], initializations: [String] = []
                let detector = language == "auto" ? LanguageDetection.whisper : LanguageDetection.none
                let files = [SpeechRouting.cohere] + (language == "auto" ? [SpeechRouting.whisper] : [])
                let wanted = [SpeechRouting.cohere] + (language == "auto" ? [SpeechRouting.whisper] : [])
                try models.configure(model: SpeechRouting.cohere, detector: detector, voiceCommands: commands, needsPrints: false,
                    prepare: { downloads.append($0) }, load: { initializations.append($0) }, unload: { _ in })
                equal(downloads, files)
                equal(initializations, wanted)
                equal(models.models, wanted)
                var detections = 0, transcriptions = 0
                models.warm(language: language, detect: { detections += 1 }, transcribe: { transcriptions += 1 })
                equal(detections, language == "auto" ? 1 : 0, "English must not detect")
                equal(transcriptions, 1)
                if commands && language != "auto" {
                    try models.configure(model: SpeechRouting.cohere, detector: detector, voiceCommands: true, needsPrints: true,
                        prepare: { expect(downloads.contains($0), "calibration uses already-cached Cohere") },
                        load: { initializations.append($0) }, unload: { _ in expect(false, "calibration unloaded a model") })
                    equal(initializations, wanted, "Cohere handles command prints without loading Whisper")
                }
            }
        }
        // These closures are the production worker's only download and initialization entry points.
        try configure(LanguageDetection.none)
        equal(prepared, [SpeechRouting.cohere], "English cold launch downloads no Whisper")
        equal(loaded, [SpeechRouting.cohere], "English cold launch initializes no Whisper")
        equal(residency.models, [SpeechRouting.cohere])
        try configure(LanguageDetection.none)
        equal(loaded.count, 1, "same selection does not reload Cohere")
        try configure(LanguageDetection.whisper)
        equal(loaded, [SpeechRouting.cohere, SpeechRouting.whisper])
        equal(prepared, loaded)
        equal(released, [])
        try configure(LanguageDetection.none)
        equal(released, [SpeechRouting.whisper], "English releases the existing detector")
        equal(residency.models, [SpeechRouting.cohere])
        equal(loaded.count, 2, "English switch initializes nothing")
        try configure(LanguageDetection.none, voiceCommands: true, needsPrints: true)
        equal(residency.models, [SpeechRouting.cohere], "stored prints use Cohere without loading Whisper")
        try configure(LanguageDetection.whisper, needsPrints: false)
        equal(loaded.count, 3, "Whisper detector loads when explicitly requested")
        try configure(LanguageDetection.none)
        equal(residency.models, [SpeechRouting.cohere])
        try configure(LanguageDetection.whisper)
        equal(loaded, [SpeechRouting.cohere, SpeechRouting.whisper, SpeechRouting.whisper, SpeechRouting.whisper])
        residency.clear { released.append($0) }
        equal(residency.models, [])
        equal(released, [SpeechRouting.whisper, SpeechRouting.whisper, SpeechRouting.cohere, SpeechRouting.whisper])

        enum Unavailable: Error { case model }
        let retry = SpeechResidency()
        var attempts: [String] = []
        do {
            try retry.configure(model: SpeechRouting.cohere, detector: LanguageDetection.whisper, voiceCommands: false, needsPrints: false,
                prepare: { _ in }, load: { key in
                    attempts.append(key)
                    if key == SpeechRouting.whisper { throw Unavailable.model }
                }, unload: { _ in })
            expect(false, "Whisper load should fail")
        } catch Unavailable.model {}
        equal(retry.models, [SpeechRouting.cohere])
        try retry.configure(model: SpeechRouting.cohere, detector: LanguageDetection.none, voiceCommands: false, needsPrints: false,
            prepare: { _ in expect(false, "English must not retry failed Whisper preparation") },
            load: { _ in expect(false, "English must not retry failed Whisper load") }, unload: { _ in })
        equal(retry.models, [SpeechRouting.cohere])
        equal(attempts, [SpeechRouting.cohere, SpeechRouting.whisper])
        equal(LanguageDetection.selected(nil), LanguageDetection.whisper)
        equal(LanguageDetection.selected("none"), LanguageDetection.none)

        // Changing a resident model's engine: a failed load leaves it not resident, and the next configure loads it.
        let switching = SpeechResidency()
        var loads: [String] = []
        func configureSwitching() throws {
            try switching.configure(model: SpeechRouting.cohere, detector: LanguageDetection.whisper, voiceCommands: false, needsPrints: false,
                prepare: { _ in }, load: { loads.append($0) }, unload: { _ in })
        }
        try configureSwitching()
        do {
            try switching.reload(SpeechRouting.cohere) { _ in throw Unavailable.model }
            expect(false, "the engine change should fail")
        } catch Unavailable.model {}
        equal(switching.models, [SpeechRouting.whisper], "a failed engine change must not leave Cohere resident")
        try configureSwitching()
        equal(loads, [SpeechRouting.cohere, SpeechRouting.whisper, SpeechRouting.cohere], "the retry loads Cohere again")
        try switching.reload(SpeechRouting.whisper) { loads.append($0) }
        equal(switching.models, [SpeechRouting.whisper, SpeechRouting.cohere], "a reload keeps the model's place")
        try switching.reload("absent") { _ in expect(false, "a model that is not resident is not reloaded") }
    }

    /// A download that a newer request for the same model reuses reports under the newer request.
    static func activeRequest() {
        let request = ActiveRequest()
        request.id = "first"
        let progress = { request.tagged(["percent": 10.0]) }
        equal(progress()["requestId"] as? String, "first")
        request.id = "second"
        equal(progress()["requestId"] as? String, "second", "progress of a reused download follows the active request")
        equal(progress()["percent"] as? Double, 10.0)
        request.id = nil
        expect(progress()["requestId"] is NSNull, "no request: JSON null")
    }

    static func main() throws {
        activeRequest()
        let args = CommandLine.arguments
        // whisper-checks --gemma gemma4-e4b=<dir> ...: the Gemma tokenizer checks alone (a further launch).
        if args.count > 2, args[1] == "--gemma" {
            section = "gemma tokenizer"
            try gemmaTokenizerTests(args.dropFirst(2).compactMap { arg -> (String, URL)? in
                let parts = arg.split(separator: "=", maxSplits: 1).map(String.init)
                return parts.count == 2 ? (parts[0], URL(fileURLWithPath: parts[1])) : nil
            })
            print("whisper-checks: \(checks - failures)/\(checks) passed (Gemma tokenizer)")
            exit(failures == 0 ? 0 : 1)
        }
        guard args.count >= 3 else {
            print("usage: whisper-checks <resources dir> <golden json> [tokenizer dir]")
            exit(2)
        }
        let worker = URL(fileURLWithPath: args[1])
        let cases = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[2]))) as! [String: Any]
        let tokenizerDir = args.count > 3 && !args[3].contains("=") ? URL(fileURLWithPath: args[3]) : nil
        // Cached cleanup models' tokenizers: "qwen35-4b=<snapshot dir>".
        let cached = args.dropFirst(3).compactMap { arg -> (String, URL)? in
            let parts = arg.split(separator: "=", maxSplits: 1).map(String.init)
            return parts.count == 2 ? (parts[0], URL(fileURLWithPath: parts[1])) : nil
        }
        let qwen = cached.filter { !$0.0.hasPrefix("gemma4") }
        // "gemma4-e4b=<snapshot dir>", "gemma4-e2b=<snapshot dir>".
        let gemma = cached.filter { $0.0.hasPrefix("gemma4") }
        let rules = try CleanupRules(contentsOf: worker.appendingPathComponent("cleanup_rules.json"))
        let vocabulary = try Vocabulary(vendor: worker.appendingPathComponent("vendor"))

        section = "test_cleanup"; cleanupTests(rules, worker)
        section = "test_vocabulary"; try vocabularyTests(vocabulary)
        section = "cleanup screen reference"; cleanupScreenTests(vocabulary, rules)
        section = "test_whisper_output"; outputTests()
        section = "test_pause_transcription"; try pauseTests()
        section = "streamed recordings"; try sessionTests()
        section = "speech residency"; try residencyTests()
        section = "Operator server client"; serverTests()
        section = "decision context"; decisionContextTests()
        section = "test_speech_activity"; speechTests(cases)
        section = "speech short circuit"
        var decodes = 0
        for speech: Bool? in [false, true, nil] {
            let text = SpeechPresence.decode(speech: speech, empty: { "" }, transcribe: { decodes += 1; return "Any spoken words." })
            equal(text, speech == false ? "" : "Any spoken words.")
        }
        equal(decodes, 2, "No-speech must never invoke the decoder; unavailable VAD fails open")
        // Probabilities from failing, quiet MacBook recordings: cue/noise spikes must not open
        // the speech gate. The overlapping final chunk cannot confirm the same audio twice.
        for probabilities: [Float] in [[0.677, 0.533, 0.323], [0.573, 0.462, 0.235], [0.479, 0.638, 0.449]] {
            var confirmation = SpeechPresence.Confirmation()
            for p in probabilities { equal(confirmation.observe(p), false) }
        }
        var weakSpeech = SpeechPresence.Confirmation()
        equal(weakSpeech.observe(0.6), false)
        equal(weakSpeech.observe(0.6, independent: false), false)
        equal(weakSpeech.observe(0.6), false)
        equal(weakSpeech.observe(0.6), true)
        var clearSpeech = SpeechPresence.Confirmation()
        equal(clearSpeech.observe(0.95), true)
        section = "cleanup guard"; guardTests(rules)
        section = "cleanup prompt"; promptTests()
        section = "layout pass"; layoutTests()
        section = "post-processing"; try postProcessingTests(rules)
        section = "private cleanup diagnostics"; diagnosticTests(rules)
        section = "review stage evidence"; reviewEvidenceTests(rules)
        section = "profanity filter"; profanityTests(rules)
        section = "speculative decoding"; speculationTests()
        section = "term fix"; termFixTests(vocabulary)
        section = "speech routing"; autoRouteTests()
        section = "stop budget and sentence parts"; try stopBudgetTests(rules)
        section = "live transcription window"; try sentenceWindowTests(rules)
        section = "post-processing by edits"; try editTests(rules)
        section = "dictionary decisions"; try decisionTests(vocabulary, rules)
        section = "dictionary notes and sounds-like variants"; try termNotesTests(vocabulary, rules)
        section = "whisper alternatives"; try alternativesTests(rules)
        section = "qwen tokenizer"; try qwenTokenizerTests(worker, qwen)
        section = "gemma tokenizer"; try gemmaTokenizerTests(gemma)
        for (_, directory) in qwen {
            let tokenizer = try QwenTokenizer(directory: directory)
            let dense = "Swamp serve\n" + (1...150).map { "Module\($0) and garden chair forest river cloud" }.joined(separator: "\n")
            let picked = vocabulary.cleanupDetails(context: dense, dictionary: (1...113).map { "Dictionary\($0)" },
                                                   tokenizer: tokenizer, language: "auto")
            expect(picked.info.tokens <= 320 && picked.info.tokens > 96, "real Qwen budget exceeds Whisper")
            equal(picked.info.tokens, tokenizer.encode(" " + picked.info.text!).count, "actual Qwen screen tokens")
            equal(picked.info.promptTokens, tokenizer.encode(picked.info.prompt!).count, "actual Qwen reference tokens")
            expect(picked.terms.contains("Swamp serve"), "nearest phrase survives a full Qwen budget")
            // The selection counts candidates against the selection without encoding it again, and
            // stops once nothing fits; the terms and their order equal the former full count's.
            expect(tokenizer.cutsBeforeComma(after: "e"), "Qwen3.5's split pattern recognized")
            expect(!tokenizer.cutsBeforeComma(after: "+") && !tokenizer.cutsBeforeComma(after: "_"), "punctuation is counted whole")
            for (index, screen) in DenseScreens.all.enumerated() {
                for (words, language, budget) in [([String](), "en", 320), ((1...113).map { "Dictionary\($0)" }, "auto", 320),
                                                  (["Forksmith", "C++"], "nl", 64), ([], "de", 7)] {
                    let before = vocabulary.cleanupDetailsBefore20261111(context: screen, dictionary: words, tokenizer: tokenizer,
                                                                         language: language, budget: budget)
                    let now = vocabulary.cleanupDetails(context: screen, dictionary: words, tokenizer: tokenizer, language: language, budget: budget)
                    equal(now.terms, before, "dense screen \(index), \(words.count) words, \(language), budget \(budget): same selection")
                }
            }
            var clock = ContinuousClock.now
            for screen in DenseScreens.all { _ = vocabulary.cleanupDetailsBefore20261111(context: screen, dictionary: [], tokenizer: tokenizer, language: "en") }
            let old = ContinuousClock.now - clock
            clock = ContinuousClock.now
            for screen in DenseScreens.all { _ = vocabulary.cleanupDetails(context: screen, dictionary: [], tokenizer: tokenizer, language: "en") }
            print("whisper-checks: cleanup reference on \(DenseScreens.all.count) dense screens: \(old) before, \(ContinuousClock.now - clock) now")
        }
        // Any other token counter (no comma cut) keeps the full count: the same selection too.
        for screen in DenseScreens.all {
            equal(vocabulary.cleanupDetails(context: screen, dictionary: [], tokenizer: Characters(), language: "en").terms,
                  vocabulary.cleanupDetailsBefore20261111(context: screen, dictionary: [], tokenizer: Characters(), language: "en"),
                  "character counter: same selection")
        }
        try differential(cases, vocabulary, worker, tokenizerDir)

        print("whisper-checks: \(checks - failures)/\(checks) passed (golden: Python \(cases["python"] ?? "?"), Unicode \(cases["unicode"] ?? "?"))")
        if tokenizerDir == nil { print("whisper-checks: tokenizer sections skipped (no cached model)") }
        if qwen.isEmpty { print("whisper-checks: Qwen tokenizer parity skipped (no cached cleanup model)") }
        if gemma.isEmpty { print("whisper-checks: Gemma 4 vocabulary checks skipped (no cached Gemma 4 model)") }
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: Ported unit tests

    static func clean(_ text: String, _ language: String = "en", _ rules: CleanupRules) -> String {
        Cleanup.cleanTranscript(text, language: language, rules: rules)
    }

    static func cleanupTests(_ rules: CleanupRules, _ worker: URL) {
        var disabled = rules
        disabled.enabled = false
        let untouched = "Um, this fucking disk holds 3 terabytes..."
        equal(clean(untouched, "en", disabled), untouched, "cleanup off preserves fillers and punctuation")
        equal(clean("Um, hello...", "en", rules), "Hello.", "cleanup on still removes fillers")
        for (before, after) in [
            ("Um, hello.", "Hello."), ("I, um, agree.", "I agree."), ("I agree, um.", "I agree."), ("Uh. Hello.", "Hello."),
            ("Um, um, hello...", "Hello."), ("um...", ""), ("I um agree", "I agree"), ("um, uh, erm.", ""),
        ] { equal(clean(before, "en", rules), after, before) }
        for text in [
            "Maybe I might like it, you know? Ah, yes!", "uh-huh", "Umberto", "\"um\" is a word.", "‘uh’ is quoted.",
            "um@example.com", "https://um.example.com", "The value is 3.14, version 1.2.3.", "Use src/.../file and ...args.",
            "Don't change €5 or 10%.", "First paragraph.\n\nSecond paragraph.",
        ] { equal(clean(text, "en", rules), text, text) }
        equal(clean("I think... maybe… yes.", "en", rules), "I think. Maybe. Yes.")
        equal(clean("Done…", "en", rules), "Done.")
        equal(clean("Ehm, er is iets.", "nl", rules), "Er is iets.")
        equal(clean("Um acht Uhr.", "de", rules), "Um acht Uhr.")
        equal(clean("Um acht Uhr.", "auto", rules), "Um acht Uhr.")
        var custom = rules
        custom.fillers["en"] = ["ah"]
        equal(clean("Ah, um, hello.", "en", custom), "Um, hello.")
        custom.normalizeEllipses = false
        equal(clean("Hello...", "en", custom), "Hello...")
        custom.enabled = false
        equal(clean("Ah, hello...", "en", custom), "Ah, hello...")
        let text = "Um, I, uh, think... maybe."
        equal(clean(clean(text, "en", rules), "en", rules), clean(text, "en", rules), "idempotent")
        equal(clean("Um, no no no, I disagree.", "en", rules), "No no no, I disagree.")
        var empty = rules
        empty.fillers["en"] = []
        equal(clean("Um, hello.", "en", empty), "Um, hello.")

        // Vendored SpeakoFlow conformance: filter_transcript = _remove_filler_words (ported
        // in Cleanup) + stutter collapse + whitespace tidying (ported below for the test).
        let root = worker.appendingPathComponent("vendor/dictation_cleanup")
        let table = (try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("data/filler_words.json")))) as? [String: [String]] ?? [:]
        let conformance = (try? JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("conformance/cases.json")))) as? [String: Any]
        let stage = ((conformance?["stages"] as? [String: Any])?["filler_and_stutter"] as? [String: Any])?["cases"] as? [[String: Any]] ?? []
        expect(!stage.isEmpty, "conformance cases missing")
        for c in stage {
            let fillers = c["custom_filler_words"] as? [String]
            equal(filterTranscript(c["text"] as! String, c["lang"] as! String, fillers, table), c["expected"] as! String, c["id"] as! String)
        }
    }

    /// Upstream `filter_transcript` (stage 2), for the conformance cases only.
    static func filterTranscript(_ text: String, _ lang: String, _ custom: [String]?, _ table: [String: [String]]) -> String {
        let base = String(lang.replacingOccurrences(of: "_", with: "-").split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)[0])
        let fillers = custom ?? table[base] ?? table["*"] ?? []
        var s = Cleanup.removeFillers(text.scalars, fillers)
        let words = Py.split(s)
        if !words.isEmpty {
            var kept: [Scalars] = []
            var i = 0
            while i < words.count {
                let lowered = Py.lower(words[i])
                if !lowered.isEmpty, lowered.allSatisfy(Py.isAlpha) {
                    var run = 1
                    while i + run < words.count, Py.lower(words[i + run]) == lowered { run += 1 }
                    kept.append(words[i])
                    i += run >= 3 ? run : 1
                } else {
                    kept.append(words[i])
                    i += 1
                }
            }
            s = Py.join(kept, " ")
        }
        // re.compile(r"\s{2,}").sub(" ", s)
        var tidy = Scalars()
        var i = 0
        while i < s.count {
            var j = i
            while j < s.count, Py.isSpace(s[j]) { j += 1 }
            if j - i >= 2 { tidy.append(" "); i = j } else { tidy.append(s[i]); i += 1 }
        }
        return String(Py.strip(tidy))
    }

    struct Characters: TokenCounter {
        func tokenCount(_ text: Scalars) -> Int { text.count }
    }

    static func vocabularyTests(_ v: Vocabulary) throws {
        let chars = Characters()
        func words(_ list: [Scalars]) -> [String] { list.map { String($0) } }
        equal(words(try Vocabulary.normalizeWords([" Orbit ", "", "orbit", "New   York", "Tauri"])), ["Orbit", "New York", "Tauri"])
        equal(words(try Vocabulary.whisperWords(["Orbit", "Tauri", "Operator"], chars, 13)), ["Orbit", "Tauri"])
        equal(words(try Vocabulary.whisperWords(["very long phrase"], chars, 5)), [])
        equal(try Vocabulary.normalizeWords((0..<60).map(String.init)).count, 50)
        expect((try? Vocabulary.normalizeWords("Orbit")) == nil, "a string is not a list")
        expect((try? Vocabulary.normalizeWords([1])) == nil, "entries must be text")
        func prompt(_ context: String, _ w: [String], _ budget: Int, _ language: String = "en") throws -> (String, [String], ContextInfo) {
            try v.promptDetails(context: context, words: w, tokenizer: chars, budget: budget, language: language)
        }
        var (p, w, info) = try prompt(String(repeating: "long screen content ", count: 100), ["Queue", "Worker"], 20)
        equal(w, ["Queue", "Worker"]); expect(p.hasSuffix("Queue, Worker"), p); expect((" " + p).unicodeScalars.count <= 20, p)
        (p, w, _) = try prompt("", ["Queue"], 223); equal(p, "Queue"); equal(w, ["Queue"])
        (p, _, _) = try prompt(String(repeating: "word ", count: 1000), [], 223); expect((" " + p).unicodeScalars.count <= 96, p)
        (p, w, _) = try prompt("", [], 223); equal(p, ""); equal(w, [])
        (p, _, info) = try prompt("pgbouncer idempotency", ["Orbit"], 223)
        equal(info.tokens, " pgbouncer, idempotency".count); equal(info.promptTokens, (" " + p).count); equal(info.reason, "included")
        (_, _, info) = try prompt("pgbouncer", ["Orbit"], 6); equal(info.tokens, 0); equal(info.reason, "budget_full")
        (_, _, info) = try prompt("", ["Orbit"], 223); equal(info.tokens, 0); equal(info.reason, "unavailable")
        (p, _, info) = try prompt(String(repeating: "This is a line of text. ", count: 30) + "The worker uses an idempotency key.", [], 223)
        expect(info.text!.contains("idempotency"), info.text!); equal(info.prompt, p); expect(info.tokens <= 96, "\(info.tokens)")
        (p, w, info) = try prompt("idempotency keys", ["Orbit"], 223)
        equal(info.text, "idempotency"); equal(p, info.text! + " " + w.joined(separator: ", ")); equal(info.prompt, p)
        (p, w, info) = try prompt("the a new and will after idempotency queue API queue", ["new"], 223)
        equal(w, ["new"]); equal(Set(info.text!.components(separatedBy: ", ").map { $0.lowercased() }), ["idempotency", "api"]); expect(p.hasSuffix(" new"), p)
        (_, _, info) = try prompt("de het een en idempotency", [], 223, "nl"); equal(info.text, "idempotency")
        (_, _, info) = try prompt("the a new and will after", [], 223); equal(info.text, ""); equal(info.reason, "filtered")
        (_, _, info) = try prompt("with if the and de het een idempotency", [], 223, "auto"); equal(info.text, "idempotency")
        (_, _, info) = try prompt("window message settings useState build_id v2 Kubernetes", [], 223, "auto")
        equal(info.text, "useState, build_id, Kubernetes")
        let far = (0..<26).flatMap { i in (0..<26).map { j in "FarTerm\(Character(UnicodeScalar(97 + i)!))\(Character(UnicodeScalar(97 + j)!))" } }
        (_, _, info) = try prompt("idempotency\n" + far.joined(separator: " "), [], 223, "en")
        expect(info.text!.hasPrefix("idempotency, "), info.text!)
        (_, _, info) = try prompt("Queue queue QUEUE idempotency Idempotency worker", ["queue worker"], 223)
        equal(info.text!.lowercased(), "idempotency")
    }

    static func segment(_ start: Double, _ end: Double, _ logprob: Double, _ text: String) -> Segment {
        Segment(start: start, end: end, text: text, tokens: [], avgLogprob: logprob, noSpeechProb: 0)
    }

    static func outputTests() {
        let spoken = segment(21.32, 27.88, -0.17, " Actual speech.")
        equal(WhisperOutput.transcriptionText([spoken, segment(30, 32, -1.27, " you")], duration: 30.5), spoken.text)
        equal(WhisperOutput.transcriptionText([segment(0, 29, -1.4, " Quiet speech")], duration: 30.5), " Quiet speech")
        equal(WhisperOutput.transcriptionText([segment(29, 30.8, -1.4, " final word")], duration: 30.5), " final word")
        equal(WhisperOutput.transcriptionText([segment(31, 35, 0, " invented")], duration: 30.5), "")
        equal(WhisperOutput.transcriptionText([], duration: 30.5), "")
        let loop = "and the other side of the screen, " + String(repeating: "the other side of the screen, ", count: 30) + "the other side of the"
        equal(WhisperOutput.collapseLoops("It shows the sidebar by default " + loop), "It shows the sidebar by default and the other side of the screen")
        equal(WhisperOutput.collapseLoops("Tauri, sidebar, " + String(repeating: "window, ", count: 40)), "Tauri, sidebar, window")
        for text in ["no no no no", "Yes, yes, yes.", "It is what it is, and it is fine."] { equal(WhisperOutput.collapseLoops(text), text) }
        equal(WhisperOutput.transcriptionText([segment(0, 3, 0, " Hi." + String(repeating: " press the button,", count: 10))], duration: 30), " Hi. press the button")
    }

    // MARK: Pause transcription

    static let rate = Pause.rate

    static func pauseTests() throws {
        func fill(_ v: Int16, _ n: Int) -> [Int16] { [Int16](repeating: v, count: n) }
        // operator-native's Silero detection places the cut; the worker needs >= 4 s unprocessed
        // audio before the detecting chunk's end and a cut inside [offset, end].
        equal(Pause.boundary(offset: 0, cut: 90400, end: 96000), 90400)
        equal(Pause.boundary(offset: 0, cut: 58400, end: rate * 4 - 1), nil)
        equal(Pause.boundary(offset: 0, cut: 58400, end: rate * 4), 58400)
        equal(Pause.boundary(offset: 90400, cut: 148400, end: 154000), nil, "under 4 s after the last cut")
        equal(Pause.boundary(offset: 90400, cut: 90400, end: 200000), nil, "cut not after the offset")
        equal(Pause.boundary(offset: 0, cut: 100000, end: 96000), nil, "cut after the native clock")

        // The recording grows in memory; `end` is the native clock, nil the whole recording.
        var recording: [Int16] = []
        var reads = 0
        func read(_ start: Int, _ end: Int?) throws -> [Int16] {
            reads += 1
            let stop = min(end ?? recording.count, recording.count)
            return start < stop ? Array(recording[start..<stop]) : []
        }
        var request: [String: Any] = ["requestId": "one", "model": "whisper-turbo", "language": "en",
                                      "dictionary": ["Operator"], "context": "", "endSeconds": 6, "cutSample": 90400]
        var decoded: [Int16] = []
        func decode(_ s: [Int16]) throws -> Decoded {
            decoded += s
            return Decoded(text: "A phrase.", duration: Double(s.count) / Double(rate), vocabulary: ["Operator"],
                           info: ContextInfo(tokens: 0, promptTokens: 0, reason: "included"), language: "en")
        }
        var cache = PauseCache()
        recording = fill(800, rate * 5) + fill(0, rate)
        try cache.prepare(request, read: read, decode: decode); equal(cache.parts.count, 1)
        try cache.prepare(request, read: read, decode: decode); equal(cache.parts.count, 1)
        recording += fill(900, rate * 5) + fill(0, rate)
        request["endSeconds"] = 12
        request["cutSample"] = 186400
        try cache.prepare(request, read: read, decode: decode); equal(cache.parts.count, 2)
        equal(cache.offset, 186400)
        recording += fill(1000, rate)
        let finished = try cache.finish(request, read: read, decode: decode)
        equal(decoded, recording, "every sample exactly once")
        equal(finished?.0.duration, 13)
        equal(finished?.1["segments"] as? Int, 2)
        equal(finished?.1["silentTail"] as? Bool, false)
        equal(cache.offset, 0)

        // Silero heard no speech after the last cut (`speechEnd` at or before it): the tail is
        // not decoded. Speech after the cut, or no `speechEnd` (detection unavailable): decoded.
        for (speechEnd, decodesTail) in [(90400, false), (12 * 4096, false), (90401, true), (nil as Int?, true)] {
            cache = PauseCache()
            decoded = []
            recording = fill(800, rate * 5) + fill(0, rate) + fill(0, rate * 3)
            request["endSeconds"] = 6
            request["cutSample"] = 90400
            try cache.prepare(request, read: read, decode: decode)
            var stop = request
            stop["speechEnd"] = speechEnd
            let result = try cache.finish(stop, read: read, decode: decode)
            equal(decoded.count, decodesTail ? recording.count : 90400, "speechEnd \(String(describing: speechEnd))")
            equal(result?.1["silentTail"] as? Bool, !decodesTail)
            equal(result?.0.duration, Double(recording.count) / Double(rate), "duration counts the skipped tail")
        }

        // Silero never scores the last partial chunk: a short last word there, after a silence that
        // Silero did hear, is decoded (the energy of the unscored chunks says speech). A breath
        // earlier in a long silent tail is still skipped.
        for (tailAudio, decodesTail, label) in [(fill(0, rate * 2) + fill(800, rate / 5), true, "a short last word"),
                                                (fill(800, rate * 3 / 10) + fill(0, rate * 3 / 2), false, "a breath, then silence")] {
            cache = PauseCache()
            decoded = []
            recording = fill(800, rate * 5) + fill(0, rate) + tailAudio
            request["endSeconds"] = 6
            request["cutSample"] = 90400
            try cache.prepare(request, read: read, decode: decode)
            var stop = request
            stop["speechEnd"] = 90400
            let result = try cache.finish(stop, read: read, decode: decode)
            equal(decoded.count, decodesTail ? recording.count : 90400, label)
            equal(result?.1["silentTail"] as? Bool, !decodesTail, label)
        }

        // The native clock bounds a pause read: samples after it wait for the next pause.
        cache = PauseCache()
        decoded = []
        recording = fill(800, rate * 5) + fill(0, rate) + fill(700, rate * 2)
        request["endSeconds"] = 6
        request["cutSample"] = 90400
        try cache.prepare(request, read: read, decode: decode)
        equal(decoded.count, 90400, "prepared up to the cut only")

        // A hint without a cut is an error (the caller falls back to the whole recording).
        cache = PauseCache()
        var noCut = request
        noCut["cutSample"] = nil
        expect((try? cache.prepare(noCut, read: read, decode: decode)) == nil, "hint without cutSample accepted")

        // Prompt or session changes cannot reuse old words.
        cache = PauseCache()
        recording = fill(800, rate * 5) + fill(0, rate)
        request["endSeconds"] = 6
        let changes: [(String, Any)] = [("requestId", "two"), ("context", "New OCR"), ("dictionary", ["Other"]),
                                        ("language", "nl"), ("model", "whisper-large")]
        for (key, value) in changes {
            try cache.prepare(request, read: read, decode: decode)
            var changed = request
            changed[key] = value
            expect(try cache.finish(changed, read: read, decode: decode) == nil, "change of \(key) reused the cache")
        }

        // Cancellation and empty partials keep the final recording authoritative.
        cache = PauseCache()
        try cache.prepare(request, read: read) { _ in Decoded(text: "", duration: 6, vocabulary: [], info: ContextInfo(tokens: 0, promptTokens: 0, reason: ""), language: "en") }
        equal(cache.offset, 0)
        try cache.prepare(request, read: read, decode: decode)
        cache.clear()
        expect(try cache.finish(request, read: read, decode: decode) == nil, "cleared cache finished")

        // A failed decode does not advance the boundary.
        cache = PauseCache()
        expect((try? cache.prepare(request, read: read) { _ in throw AudioError(description: "Inference failed") }) == nil, "failure not raised")
        equal(cache.offset, 0)

        // A recording that cannot be read fails, so the caller falls back.
        expect((try? cache.prepare(request, read: { _, _ in throw AudioError(description: "missing") }, decode: decode)) == nil, "missing audio accepted")
    }

    // MARK: Post-processing (model cleanup)

    static func guardTests(_ rules: CleanupRules) {
        let terms = ["Qwen", "Tauri", "Forksmith", "devbox.local", "Claude Code"]
        func check(_ original: String, _ cleaned: String, _ language: String = "en") -> CleanupGuard.Verdict {
            CleanupGuard.check(original: original, cleaned: cleaned, language: language, terms: terms,
                               fillers: rules.fillers[language] ?? [])
        }
        // Wanted (from the spec and the kinds of edits real dictations need).
        for (original, cleaned) in [
            ("merge to do or APR we could", "Merge to-do or a PR; we could"),
            ("so I think we should merge to do or APR we could also wait", "So I think we should merge to do or a PR. We could also wait."),
            ("Got it", "Got it."),
            ("got it thanks", "Got it, thanks."),
            ("um I think the the build is fine", "I think the build is fine."),
            ("we use quen in the towery app", "We use Qwen in the Tauri app."),
            ("let's ask fork smith", "Let's ask Forksmith."),
            ("ship it to devbox dot local", "Ship it to devbox.local."),
            ("I use cloud code every day", "I use Claude Code every day."),
            ("ok so you know we can ship it", "Okay, so we can ship it."),
            ("I mean it works now", "It works now."),
            ("yes and the final review is outside the scope of orbit correct", "Yes, and the final review is outside the scope of Orbit. Correct?"),
            ("do the recording stored somewhere", "Do the recordings stored somewhere?"),
            ("this is a apple and these are pears", "This is an apple and these are pears."),
            ("go to the, to the store", "Go to the store."),
            ("ehm ik denk dat het werkt", "Ik denk dat het werkt.", ),
            ("I use cloud code and T three code", "I use Claude Code and T3 Code."),
            ("it has four layers and twenty heads", "It has 4 layers and 20 heads."),
        ] {
            let lang = original.hasPrefix("ehm") ? "nl" : "en"
            let v = check(original, cleaned, lang)
            expect(v.accepted, "rejected (\(v.reason)): \(original) -> \(cleaned)")
        }
        // Unwanted: rephrasing, assistant answers, person changes, invented words.
        for (original, cleaned, reason) in [
            ("Got it", "Understood.", "rewrite"),
            ("is it still running on my Mac", "Is it still running on your Mac?", "person"),
            ("can you go through my plan", "Let's go through your plan.", "person"),
            ("make sure it works", "I will ensure it works.", "person"),
            ("the break limited endpoint", "The breakfast limited endpoint.", "rewrite"),
            ("what is the capital of France", "The capital of France is Paris.", "insertion"),
            ("write a poem about the sea", "Here is a poem about the sea.", "rewrite"),
            ("summarize this document", "Summarize this document. Sure, I can help with that.", "person"),
            ("summarize this document", "Summarize this document. Sure, that is easy.", "insertion"),
            ("then we test it on staging and then we ship it", "Then we test it on Staging, and finally we ship it.", "rewrite"),
            ("we ship it to devbox dot local", "We ship it to Devbox.", "edits"),
            ("we ship it to devbox dot local now", "We ship it now.", "deletion"),
            ("we symlinked it", "We simulated it.", "rewrite"),
            ("it has four layers", "It has four sheep.", "rewrite"),
            ("kun je kijken of de app nog draait op mijn mac", "Can you check if the app is still running on my Mac?", "person"),
            ("dit is zo gaaf", "This is so nice.", "rewrite"),
            ("it works", "", "empty"),
            ("it works", "...", "empty"),
        ] {
            let lang = ["kun", "dit"].contains(where: original.hasPrefix) ? "nl" : "en"
            let v = check(original, cleaned, lang)
            expect(!v.accepted, "accepted: \(original) -> \(cleaned)")
            equal(v.reason, reason, "\(original) -> \(cleaned)")
        }
        // The edit budget: 20% of the spoken words, at least one.
        equal(check("we saved the recording", "We saved the recordings.").accepted, true, "one similar word in four")
        equal(check("we saves the recording", "We saved the recordings.").reason, "edits", "two similar words in four")
        equal(check("one two three four five six seven eight nine ten", "one two three four five six seven eight nine").edits, 1)
        // A term only replaces a word that looks like it.
        equal(check("we use python here", "We use Qwen here.").reason, "rewrite")
        // Words and letters.
        equal(CleanupGuard.words("It's devbox.local, a to-do; e.g. ‘x’ 3.5"), ["It's", "devbox.local", "a", "to-do", "e.g", "x", "3.5"])
        equal(String(String.UnicodeScalarView(CleanupGuard.letters(["a", "PR"]))), "apr")
    }

    /// Operator Dev's layout pass (Text/Layout.swift): the word check, the reply, freezing.
    static func layoutTests() {
        equal(Layout.words("Pay 1.5 for a re-sign; (it’s) devbox.local, Café!\n- x"),
              ["pay", "1.5", "for", "a", "re-sign", "it's", "devbox.local", "cafe", "x"])
        expect(!Layout.sameWords(input: "Pay 1.5 now.", output: "Pay 15 now."), "a number keeps its point")
        expect(!Layout.sameWords(input: "Please re-sign it.", output: "Please resign it."), "a hyphen is part of the word")
        expect(Layout.sameWords(input: "Café, said “Nick”.", output: "Cafe said 'Nick'"), "case, diacritics and quotes are not words")
        let list = "So, I want three apples, four bananas, and three oranges."
        expect(Layout.sameWords(input: list, output: "So, I want:\n- three apples\n- four bananas\n- three oranges"), "a list keeps the words")
        expect(!Layout.sameWords(input: list, output: "So, I want:\n- three apples\n- four bananas"), "a dropped item")
        expect(!Layout.sameWords(input: "Here's my list:", output: "Here's my list:\n- Operator"), "an invented item")
        expect(!Layout.sameWords(input: "We went home.", output: "We drove home."), "a changed word")
        expect(!Layout.sameWords(input: "milk eggs", output: "eggs milk"), "a changed order")
        // A conjunction may go right before a list's last item, in the dictation's language only.
        expect(Layout.sameWords(input: "We moeten A, B en C doen.", output: "We moeten:\n- A\n- B\n- C doen.", language: "nl"), "Dutch 'en' may go")
        expect(!Layout.sameWords(input: "We moeten A, B en C doen.", output: "We moeten:\n- A\n- B\n- C doen.", language: "en"), "not in English")
        expect(Layout.sameWords(input: "Kies: melk of suiker.", output: "Kies:\n- melk\n- suiker.", language: "nl-NL"), "Dutch 'of'")
        expect(!Layout.sameWords(input: "Kies: melk of suiker.", output: "Kies:\n- melk\n- suiker.", language: "en"), "English has no 'of' conjunction")
        expect(!Layout.sameWords(input: "A cup of tea:\n- milk", output: "A cup tea:\n- milk", language: "nl"), "a conjunction stays where no item starts")
        expect(!Layout.sameWords(input: "We want milk and eggs.", output: "We want milk eggs.", language: "en"), "a conjunction stays outside a list")
        expect(!Layout.sameWords(input: "A:\n- milk and eggs\n- bread", output: "A:\n- milk eggs\n- bread", language: "en"), "and inside an item that is not the last")
        expect(Layout.sameWords(input: "A: milk and eggs or bread.", output: "A:\n- milk and eggs\n- bread.", language: "en"), "only the one before the last item")
        expect(Layout.sameWords(input: "Kies: melk of suiker.", output: "Kies:\n- melk\n- suiker."), "unknown language: every language's conjunctions")
        equal(Layout.lastItemStarts("A:\n- b c\n- d\n\nE:\n- f"), [3, 5])
        equal(Layout.parse("\nOn another note.").map { "\($0.newParagraph)|\($0.text)" }, "true|On another note.")
        equal(Layout.parse("Open:\nA:\n- b\n\n\n\nC.\n").map { "\($0.newParagraph)|\($0.text)" }, "false|A:\n- b\n\nC.")
        equal(Layout.parse(" \n ").map { $0.text }, nil)
        equal(Layout.parse("A:\n- b\nC.").map { $0.text }, "A:\n- b\n\nC.", "text after a list starts a paragraph")
        equal(Layout.parse("A:\n- b\n\n- c").map { $0.text }, "A:\n- b\n- c", "no break between two items")
        equal(Layout.join("A.", endsParagraph: true, "B."), "A.\n\nB.")
        equal(Layout.join("A:\n- b", endsParagraph: false, "- c"), "A:\n- b\n- c")
        equal(Layout.join("A b.", endsParagraph: false, "C."), "A b. C.")
        equal(Layout.lastWords("one two\n\n- three\n- four", 3), "two\n\n- three\n- four")
        // The state: an accepted layout, a list that ends (its paragraph freezes), a rejected reply.
        var state = LayoutState()
        state.apply("I'll give you a list.", new: "I'll give you a list.")
        state.apply("I'll give you a list. I want:\n- two pears\n- a melon", new: "I want two pears and a melon.")
        equal(state.open, "I'll give you a list. I want:\n- two pears\n- a melon")
        state.apply("I'll give you a list. I want:\n- two pears\n- a melon\n\nThat's it.", new: "That's it.")
        equal(state.frozen, "I'll give you a list. I want:\n- two pears\n- a melon")
        equal(state.open, "That's it.")
        state.apply("That's it. Bye and Operator.", new: "Bye.")
        equal(state.rejected, 1)
        equal(state.text, "I'll give you a list. I want:\n- two pears\n- a melon\n\nThat's it. Bye.")
        state.apply(nil, new: "Done.")
        equal(state.rejected, 1, "no reply is no rejection")
        equal(state.open, "That's it. Bye. Done.")
        // A new paragraph right after frozen text.
        var after = LayoutState(frozen: "A.", frozenEndsParagraph: false)
        after.apply("\nB.", new: "B.")
        equal(after.text, "A.\n\nB.")
        // A long open block freezes: a paragraph whole, a list but its last two lines.
        let long = (1...160).map { "w\($0)" }.joined(separator: " ")
        var prose = LayoutState()
        prose.apply(long, new: long)
        equal(prose.open, "")
        equal(prose.frozenEndsParagraph, false)
        var items = LayoutState()
        let lines = "Intro:\n- " + long + "\n- a\n- b"
        items.apply(lines, new: lines.replacingOccurrences(of: "\n- ", with: " ").replacingOccurrences(of: "\n", with: " "))
        equal(items.open, "- a\n- b")
        equal(items.text, lines)
        equal(LayoutPrompt.part(done: "", open: "", new: "Hi.").first, .text("Open:\nNew: Hi."))
        equal(LayoutPrompt.part(done: "Old.", open: "A:\n- b", new: "C.").first, .text("Done: Old.\nOpen:\nA:\n- b\nNew: C."))
        equal(LayoutPrompt.fixedPrefix().filter { $0 == .start }.count, 2 + 2 * LayoutPrompt.examples.count, "turns")
        for (user, assistant) in LayoutPrompt.examples {
            let parts = user.components(separatedBy: "Open:\n").last!.components(separatedBy: "New: ")
            expect(Layout.sameWords(input: parts[0].replacingOccurrences(of: "\n", with: " ") + " " + parts[1], output: assistant),
                   "an example keeps its words: \(assistant.prefix(30))")
        }
    }

    static func cleanupScreenTests(_ v: Vocabulary, _ rules: CleanupRules) {
        let dictionary = (1...113).map { "Dictionary\($0)" }
        func details(_ context: String, _ words: [String] = [], budget: Int = 320)
            -> (terms: [String], info: ContextInfo) {
            v.cleanupDetails(context: context, dictionary: words, tokenizer: Characters(), language: "en", budget: budget)
        }
        let example = "So, please prioritize getting that CPU of Swamp serve under control."
        let picked = details(example, dictionary)
        expect(picked.terms.contains("Swamp serve"), "common-word phrase beside the caret reaches Qwen")
        expect(picked.terms.contains("CPU"), "distinctive acronym kept")
        equal(Array(picked.terms.prefix(60)), Array(dictionary.prefix(60)), "Dictionary coverage unchanged")
        expect(CleanupPrompt.reference(picked.terms).contains("Swamp serve"), "113 Dictionary terms cannot starve screen")
        equal(picked.info.prompt, CleanupPrompt.reference(picked.terms), "preview is the actual reference")
        equal(picked.info.text, picked.terms.dropFirst(60).joined(separator: ", "))
        let verdict = CleanupGuard.check(original: "prioritize the CPU of swamp surf",
            cleaned: "Prioritize the CPU of Swamp serve.", language: "en", terms: picked.terms, fillers: [])
        expect(verdict.accepted, "screen reference permits surf to serve")
        expect(!CleanupGuard.check(original: "prioritize the CPU of swamp surf",
            cleaned: "Prioritize the CPU of Swamp serve.", language: "en", terms: dictionary, fillers: []).accepted,
            "negative control: without the reference surf to serve is rejected")
        let processor = PostProcessor(model: FakeModel(), rules: rules, terms: picked.terms, dictionary: dictionary)
        expect(processor.terms.contains("Dictionary113"), "guard keeps every Dictionary entry beyond the Reference cap")
        equal(processor.reference, CleanupPrompt.reference(picked.terms), "guard coverage does not expand the Reference")
        let order = details("CPU of Swamp serve\ndoctor-read and garden chair")
        equal(order.terms, ["CPU", "doctor-read", "Swamp serve", "garden chair"], "distinctive first; each phase nearest-first")
        let duplicate = details("CPU\nswamp serve\nSWAMP SERVE\nDoctor-read",
                                ["cpu", "SWAMP serve", "doctor-read"])
        equal(duplicate.info.text, "", "case-insensitive Dictionary and screen dedupe")
        let stop = details("the and please of 123 456 an to so")
        equal(stop.info.text, "", "stop words, numbers and short words dropped")
        let boundaries = details("garden, chair. table\nforest river cloud wind")
        equal(boundaries.terms, ["garden", "chair", "table", "forest river cloud", "wind"], "punctuation, lines, three-word bound")
        let bounded = details(example, dictionary, budget: 24)
        expect(bounded.info.tokens <= 24, "screen has its own hard token budget")
        expect(!bounded.info.text!.isEmpty, "Dictionary cannot consume the screen budget")
        equal(details(example, dictionary, budget: 0).info.reason, "budget_full")
        let beyondCap = details(example, dictionary + ["Swamp serve"])
        expect(beyondCap.terms.contains("Swamp serve"), "an unsent Dictionary term may still earn a screen slot")
        let repeated = details(example + "\n" + example, dictionary)
        equal(repeated.terms, picked.terms, "repeated OCR lines dedupe")
        equal(details(example, dictionary).terms, picked.terms, "prefill and Stop selection is deterministic")
        // A wall of identifiers still leaves room for the nearest ordinary phrase.
        let wall = details("Swamp serve\n" + (1...80).map { "Module\($0)" }.joined(separator: "\n"))
        expect(wall.terms.contains("Swamp serve"), "distinctive terms leave room for phrases")
        // The common words remain absent from Whisper's original prompt.
        let whisper = try! v.promptDetails(context: example, words: [], tokenizer: Characters(), budget: 223, language: "en")
        expect(!whisper.info.text!.lowercased().contains("swamp"), "Whisper selection unchanged")
    }

    static func promptTests() {
        let fixed = CleanupPrompt.fixedPrefix()
        equal(fixed.first, .start)
        equal(fixed.last, .text("user\n"))
        equal(fixed.filter { $0 == .start }.count, 2 + 2 * CleanupPrompt.examples.count, "turns")
        expect(fixed.allSatisfy { if case .token = $0 { return false }; return true }, "no think tokens in examples")
        equal(CleanupPrompt.reference([]), "")
        equal(CleanupPrompt.reference(["Qwen", " qwen ", "", "MLX\nSwift", "Tauri"]), "Reference: Qwen, MLX Swift, Tauri\n")
        equal(CleanupPrompt.referenceTerms((0..<100).map { "t\($0)" }, limit: CleanupPrompt.maxDictionaryTerms).count, 60)
        equal(CleanupPrompt.reference((0..<100).map { "t\($0)" }).split(separator: ",").count, 100)
        equal(CleanupPrompt.part("hello\nthere", before: ""),
              [.text("Text: hello there"), .end, .text("\n"), .start, .text("assistant\n"),
               .token("<think>"), .text("\n\n"), .token("</think>"), .text("\n\n")])
        let long = (1...100).map { "w\($0)" }.joined(separator: " ")
        let withBefore = CleanupPrompt.part("x", before: long)
        equal(withBefore.first, .text("Before: " + (41...100).map { "w\($0)" }.joined(separator: " ") + "\nText: x"))
        equal(Array(withBefore.suffix(4)), [.token("<think>"), .text("\n\n"), .token("</think>"), .text("\n\n")])
        equal(CleanupPrompt.output("<think>\n\n</think>\n\nHello.", original: "hello"), "Hello.")
        equal(CleanupPrompt.output("Text: Hello.", original: "hello"), "Hello.")
        equal(CleanupPrompt.output("\"Hello.\"", original: "hello"), "Hello.")
        equal(CleanupPrompt.output("\"Hello.\"", original: "\"hello\""), "\"Hello.\"")
    }

    /// A stand-in model: answers from a table, records its calls, can be slow.
    final class FakeModel: CleanupModel {
        var filtersProfanity = false
        var replies: [String: String] = [:]
        var calls: [(text: String, reference: String, before: String)] = []
        var offered: [[Alternative]] = []
        var delay: TimeInterval = 0
        var now: TimeInterval = 0
        func complete(_ text: String, reference: String, before: String, alternatives: [Alternative], deadline: TimeInterval) -> String? {
            calls.append((text, reference, before))
            offered.append(alternatives)
            now += delay
            if now > deadline { return nil }
            return replies[text] ?? text
        }
    }

    /// A stand-in language model for speculative decoding with both cache kinds: a key-value
    /// cache (a list of positions, cut on rollback) and a recurrent state (a hash folded over
    /// every token, which a rollback must rebuild from the state before the window). Its greedy
    /// choice follows `reply` while the tokens after the prompt are a prefix of it; anything else
    /// gets a token no draft proposes. Every call checks that both caches hold exactly the tokens
    /// accepted so far.
    final class FakeDraftModel: DraftModel {
        let prompt: [Int]
        let reply: [Int]
        var limit = 64
        var kv: [Int]
        var state: UInt64
        var window: (state: UInt64, tokens: [Int])?
        var calls: [[Int]] = []
        var keeps: [(Int, Int)] = []
        var consistent = true
        static func fold(_ state: UInt64, _ token: Int) -> UInt64 { (state ^ UInt64(token)) &* 0x100000001b3 }

        init(prompt: [Int], reply: [Int]) {
            self.prompt = prompt
            self.reply = reply
            kv = prompt
            state = prompt.reduce(0xcbf29ce484222325, FakeDraftModel.fold)
        }

        /// The greedy choice after `history` (prompt included).
        func choice(after history: [Int]) -> Int {
            let after = Array(history.dropFirst(prompt.count))
            return after.count < reply.count && Array(reply.prefix(after.count)) == after ? reply[after.count] : 9999
        }

        func verify(_ tokens: [Int]) -> [Int] {
            calls.append(tokens)
            if state != kv.reduce(0xcbf29ce484222325, FakeDraftModel.fold) { consistent = false }
            window = (state, tokens)
            var out: [Int] = []
            for token in tokens {
                kv.append(token)
                state = FakeDraftModel.fold(state, token)
                out.append(choice(after: kv))
            }
            return out
        }

        func keep(_ kept: Int, of count: Int) {
            keeps.append((kept, count))
            guard let w = window, w.tokens.count == count, kept >= 1, kept < count else { consistent = false; return }
            kv.removeLast(count - kept)
            state = w.tokens.prefix(kept).reduce(w.state, FakeDraftModel.fold)
            window = nil
        }

        func windowLimit() -> Int { limit }
    }

    static func speculationTests() {
        equal(VerificationWindow.queries(headDim: 256, gqa: 8), 4, "E2B sliding")
        equal(VerificationWindow.queries(headDim: 256, gqa: 4), 8, "E4B sliding")
        equal(VerificationWindow.queries(headDim: 512, gqa: 4), 1, "global attention")
        equal(PromptLookup.gemmaLengths(gqa: 8).max(), 15)
        equal(PromptLookup.gemmaLengths(gqa: 4).max(), 11)
        func check(_ inputs: [Int], _ choices: [Int], _ kept: Int, _ next: Int?, margins: [Float]? = nil) {
            let prefix = PreviousPass.prefix(inputs: inputs, choices: choices,
                margins: margins ?? Array(repeating: 1, count: choices.count), eos: 0)
            equal(prefix.kept, kept, "KV rows retained")
            equal(prefix.next, next, "nil retries the guarded input serially")
        }
        check([], [], 0, nil)
        check([1, 2, 3, 4], [9, 3, 4, 5], 1, 9)
        check([1, 2, 3, 4], [2, 9, 4, 5], 2, 9)
        check([1, 2, 3, 4], [2, 3, 9, 5], 3, 9)
        check([1, 2, 3, 4], [2, 3, 4, 5], 4, 5)
        check([1, 2, 3, 4], [2, 0, 4, 5], 2, 0)
        check([1, 2], [2, 0], 0, nil, margins: [0, 1])
        check([1, 2], [2, 0], 1, nil, margins: [0.5, 0.49])
        check([1, 2], [2, 0], 2, 0, margins: [0.5, 0.5])
        let stop: Set<Int> = [0]
        // Plain greedy decoding with the same model: one token per step.
        func greedy(_ prompt: [Int], _ reply: [Int], limit: Int) -> [Int] {
            let model = FakeDraftModel(prompt: prompt, reply: reply)
            var out: [Int] = []
            var next = model.choice(after: prompt)
            while !stop.contains(next) {
                out.append(next)
                if out.count >= limit { break }
                next = model.verify([next])[0]
            }
            return out
        }
        func speculate(_ prompt: [Int], _ source: [Int], _ reply: [Int], limit: Int = 100, window: Int = 64,
                       deadline: TimeInterval = .infinity) -> (SpeculativeGreedy.Result, FakeDraftModel) {
            let model = FakeDraftModel(prompt: prompt, reply: reply)
            model.limit = window
            var lookup = PromptLookup(sources: [source + [0]])
            var clock = 0.0
            let result = SpeculativeGreedy.run(first: model.choice(after: prompt), model: model, lookup: &lookup, stop: stop,
                                               limit: limit, deadline: deadline, now: { clock += 1; return clock })
            return (result, model)
        }
        // Transcript 11..30; the reply drops a filler (12), changes a word (15 → 115), inserts
        // punctuation (500 after 20), and ends with its own token (501) before the stop.
        let source = Array(11...30)
        let prompt = [1, 2, 3] + source + [4, 5]
        var reply = source.filter { $0 != 12 }
        reply[reply.firstIndex(of: 15)!] = 115
        reply.insert(500, at: reply.firstIndex(of: 21)!)
        reply += [501, 0]
        let expected = greedy(prompt, reply, limit: 100)
        equal(Array(expected.suffix(2)), [30, 501])
        let (result, model) = speculate(prompt, source, reply)
        equal(result.tokens, expected, "speculative = greedy")
        expect(!result.timedOut, "no timeout")
        expect(model.consistent, "both caches hold exactly the accepted tokens after every rollback")
        expect(result.passes < expected.count / 2, "fewer passes than tokens: \(result.passes) for \(expected.count)")
        expect(!model.keeps.isEmpty, "drafts were rejected and rolled back")
        expect(result.accepted > 0 && result.accepted < result.drafted, "some drafted tokens kept, some not")
        // Each window starts with the last chosen token; drafts never pass the limit.
        let (limited, limitedModel) = speculate(prompt, source, reply, limit: 7)
        equal(limited.tokens, greedy(prompt, reply, limit: 7), "limit")
        expect(limitedModel.consistent, "limit: consistent caches")
        // One-token windows (attention past the exact range): plain steps.
        let (narrow, narrowModel) = speculate(prompt, source, reply, window: 1)
        equal(narrow.tokens, expected, "one-token windows")
        expect(narrowModel.calls.allSatisfy { $0.count == 1 } && narrow.drafted == 0, "no drafts in one-token windows")
        // A stop token inside an accepted draft ends the reply there.
        let (stopped, _) = speculate(prompt, source, Array(source.prefix(5)) + [0])
        equal(stopped.tokens, Array(source.prefix(5)), "stop inside a draft")
        // The deadline ends it, as with one-token steps.
        let (late, _) = speculate(prompt, source, reply, deadline: 3)
        expect(late.timedOut, "deadline")
        // A reply that copies nothing: every draft is rejected, the result is still greedy's.
        let other = Array(200...230) + [0]
        let (rejected, rejectedModel) = speculate(prompt, source, other)
        equal(rejected.tokens, greedy(prompt, other, limit: 100), "nothing copied")
        expect(rejectedModel.consistent, "nothing copied: consistent caches")

        // Prompt lookup: a matched suffix continues after its occurrence nearest the cursor; with
        // no match it continues where the last match ended; lengths follow the match.
        var lookup = PromptLookup(sources: [[1, 2, 3, 4, 1, 2, 5, 6, 7, 8, 9]], lengths: [1, 2, 3, 4])
        equal(lookup.draft(after: [], count: 10), [1], "empty reply: the start")
        equal(lookup.draft(after: [1, 2], count: 10), [3, 4, 1], "two-token match")
        equal(lookup.draft(after: [1, 2, 3, 4, 1, 2], count: 10), [5, 6, 7, 8], "three-token match after the cursor")
        equal(lookup.draft(after: [1, 2, 3, 4, 1, 2, 5, 77], count: 10), [5], "no match: from the cursor")
        equal(lookup.draft(after: [9], count: 10), [5], "a final token has nothing after it")
        equal(lookup.draft(after: [1, 2], count: 1), [5], "count caps the draft")
    }

    static func alternativesTests(_ rules: CleanupRules) throws {
        // Token texts of a fake vocabulary; ids >= 100 are special or timestamp tokens.
        let vocab: [Int: String] = [1: " a", 2: " simple", 3: " cute", 4: " queue", 5: " listener", 6: ",", 7: ".",
                                    8: " on", 9: " Ny", 10: "x", 11: " Nick", 12: "'s", 13: " machine", 14: " 4", 15: "-",
                                    16: "9", 17: "2", 18: " errors", 19: " Cute", 20: " and", 21: " the", 22: " sim",
                                    23: " linked", 24: " symlinked", 25: " to"]
        func text(_ t: Int) -> String? { t < 100 ? vocab[t] : nil }
        func step(_ position: Int, _ token: Int, _ lp: Float, _ top: [(Int, Float)]) -> Alternatives.Step {
            Alternatives.Step(position: position, token: token, logprob: lp, top: top.map { (token: $0.0, logprob: $0.1) })
        }
        // Close calls only; runner-ups that spell the same (case) or punctuation are no spots;
        // punctuation chosen: only a runner-up that continues the word.
        let steps = [
            step(10, 3, -0.6, [(3, -0.6), (4, -1.2), (19, -1.0), (100, -2)]),   // cute | queue (gap 0.6), Cute same letters
            step(11, 5, -0.1, [(5, -0.1), (2, -3.0)]),                          // listener: sure
            step(12, 20, -0.5, [(20, -0.5), (7, -1.0)]),                        // and | "." : punctuation runner-up
            step(13, 15, -0.7, [(15, -0.7), (17, -1.0), (21, -1.1)]),           // "-" | "2" continues; " the" starts a word
            step(14, 9, -0.9, [(9, -0.9), (11, -2.2), (8, -2.5)]),              // Ny | Nick (gap 1.3); on: p < 0.1
            step(15, 21, -0.2, [(21, -0.2), (1, -1.9)]),                        // the | a: gap 1.7 too large
            step(16, 100, -0.1, [(100, -0.1), (5, -0.3)]),                      // a timestamp chosen
        ]
        let found = Alternatives.branches(steps, text: text)
        equal(found.map { [$0.position, $0.token] }, [[10, 4], [13, 17], [14, 11]], "branches")
        equal(found.map { ($0.gap * 10).rounded() }, [6, 3, 13], "gaps")
        // At most perWindow spots, the closest calls.
        let many = (0..<10).map { step($0, 3, -0.5, [(3, -0.5), (4, -0.5 - Float($0) * 0.1)]) }
        equal(Alternatives.branches(many, text: text).map(\.position), Array(0..<Alternatives.perWindow), "closest spots")
        // Word spans: tokens of "<sot> a simple cute listener , on Ny x machine 4 - 9 errors <eot>". A
        // branch must rejoin Whisper's sequence: after the chosen word, or a word or two later.
        let tokens = [100, 1, 2, 3, 5, 6, 8, 9, 10, 13, 14, 15, 16, 18, 101]
        func span(_ position: Int, _ alt: Int, _ boundary: Int, in sequence: [Int] = tokens) -> [String]? {
            Alternatives.span(sequence, position: position, first: 1, alternative: vocab[alt]!, boundary: boundary, text: text)?
                .map { vocab[sequence[$0]]! }
        }
        equal(span(3, 4, 5), [" cute"], "a word for a word")
        equal(span(7, 11, 13), [" Ny", "x"], "the chosen word's rest")
        equal(span(11, 17, 18), [" 4", "-", "9"], "inside a word")
        equal(span(5, 12, 8), [" listener", ","], "a runner-up that continues the word before")
        equal(span(6, 12, 9), [" on"], "not past punctuation")
        equal(span(13, 5, 101), [" errors"], "rejoins at the end")
        equal(span(3, 1, 3), nil, "an inserted word is no replacement")
        equal(span(3, 4, 21), nil, "a branch that never rejoins")
        equal(span(1, 24, 25, in: [100, 22, 23, 25, 101]), [" sim", " linked"], "a merge")
        // Collected per span; same-letter options and long phrases dropped.
        let collected = Alternatives.collect(heard: { r in r.map { vocab[tokens[$0]]! }.joined() }, options: [
            (span: 3..<4, text: " queue", gap: 0.6), (span: 3..<4, text: " Cute", gap: 0.7), (span: 3..<4, text: " kyu", gap: 0.9),
            (span: 3..<4, text: " q", gap: 1.0), (span: 7..<9, text: " Nick's", gap: 1.3), (span: 10..<13, text: " 429", gap: 0.3),
            (span: 1..<3, text: " one two three four", gap: 0.1), (span: 1..<3, text: " simple", gap: 0.1),
            (span: 3..<4, text: " cute listener", gap: 0.2),
        ])
        func gap(_ g: Float) -> Double { Double(g) }
        equal(collected, [Alternative(heard: "cute", options: ["queue", "kyu"], gap: gap(0.6)),
                          Alternative(heard: "Nyx", options: ["Nick's"], gap: gap(1.3)), Alternative(heard: "4-9", options: ["429"], gap: gap(0.3))])
        // Offered only where the words are still in the text (filler rules may remove some).
        let gone = Alternative(heard: "um", options: ["I'm"], gap: 0.1)
        equal(Alternatives.present(collected + [gone], in: "a simple cute listener on Nyx machine, 4-9 errors"), collected)
        equal(Alternatives.present((0..<10).map { Alternative(heard: "w\($0)", options: ["v"], gap: Double(10 - $0)) },
                                   in: (0..<10).map { "w\($0)" }.joined(separator: " ")).map(\.heard),
              (10 - Alternatives.perCall..<10).map { "w\($0)" }, "the closest calls, in text order")
        // A reference term is never second-guessed.
        equal(Alternatives.present(collected, in: "a simple cute listener on Nyx machine", terms: ["Nyx", "Claude Code"]).map(\.heard), ["cute"])
        equal(Alternatives.present([Alternative(heard: "code", options: ["coat"], gap: 1)], in: "claude code", terms: ["Claude Code"]), [])
        equal(Alternatives.substituted("a simple cute listener on Nyx machine", collected), "a simple queue listener on Nick's machine")
        equal(Alternatives.substituted("a simple cute listener", collected, option: 1), "a simple kyu listener")

        // The prompt line, only with alternatives (the prompt is otherwise unchanged).
        equal(CleanupPrompt.unsure([]), "")
        equal(CleanupPrompt.unsure(Array(collected.prefix(2))),
              CleanupPrompt.unsureLabel + "\"cute\" (or \"queue\" or \"kyu\"), \"Nyx\" (or \"Nick's\")\n")
        equal(CleanupPrompt.part("x", before: "", alternatives: []), CleanupPrompt.part("x", before: ""))
        equal(CleanupPrompt.part("x", before: "b", alternatives: [collected[2]]).first,
              .text("Before: b\n" + CleanupPrompt.unsureLabel + "\"4-9\" (or \"429\")\nText: x"))

        // The guard: choosing an offered alternative is free; nothing else loosens.
        func check(_ original: String, _ cleaned: String, _ alts: [Alternative]) -> CleanupGuard.Verdict {
            CleanupGuard.check(original: original, cleaned: cleaned, language: "en", terms: [], fillers: rules.fillers["en"] ?? [],
                               alternatives: alts)
        }
        let queue = [Alternative(heard: "cute", options: ["queue"], gap: 0.6)]
        equal(check("a simple cute listener", "A simple queue listener.", []).reason, "rewrite", "without the alternative")
        var v = check("a simple cute listener", "A simple queue listener.", queue)
        expect(v.accepted, "an offered alternative is free (\(v.reason))")
        equal(v.applied, [CleanupGuard.Applied(heard: "cute", chosen: "queue")]); equal(v.edits, 0)
        v = check("on Nyx machine and 4-9 errors", "On Nick's machine and 429 errors.", Array(collected.suffix(2)))
        expect(v.accepted, "Nick's, 429 (\(v.reason))"); equal(v.applied.map(\.chosen), ["Nick's", "429"])
        equal(check("a simple cute listener", "A simple kyu listener.", queue).reason, "rewrite", "an option not offered")
        equal(check("a simple cute listener", "A simple queue talker.", queue).reason, "rewrite", "other words still count")
        equal(check("a cute listener", "A queue listener, I think.", queue).reason, "person", "insertions still count")
        equal(check("is it on my Mac", "Is it on your Mac?", [Alternative(heard: "my", options: ["your"], gap: 0.2)]).reason, "person",
              "an alternative never changes the person")
        equal(check("the cute listener", "The queue listener.", queue).applied.count, 1)

        // The pipeline: offered alternatives reach the model, applied ones come back.
        let model = FakeModel()
        let processor = PostProcessor(model: model, rules: rules, terms: [], clock: { model.now })
        model.replies = ["a simple cute listener": "A simple queue listener.", "um it works": "It works."]
        var o = processor.run("a simple cute listener", language: "en", alternatives: queue + [gone])
        equal(o.status, .cleaned); equal(o.offered, queue); equal(model.offered.last ?? [], queue)
        equal(o.applied, [CleanupGuard.Applied(heard: "cute", chosen: "queue")])
        o = processor.run("a simple cute listener", language: "en")
        equal(o.status, .kept, "without alternatives the guard keeps the transcript")
        let combined = PostProcessor.combine(original: "a simple cute listener", parts: [
            processor.run("a simple cute listener", language: "en", alternatives: queue)])
        let summary = combined.summary["alternatives"] as? [String: [[String: Any]]]
        equal(summary?["offered"]?.count, 1); equal(summary?["applied"]?.first?["chosen"] as? String, "queue")
        expect(PostProcessor.combine(original: "x", parts: [processor.run("um it works", language: "en")]).summary["alternatives"] == nil,
               "no alternatives: no summary")
    }

    static func reviewEvidenceTests(_ rules: CleanupRules) {
        var entries: [[String: Any]] = []
        ReviewTrace.sink = { entries.append($0) }
        defer { ReviewTrace.sink = nil }
        let model = FakeModel()
        let input = "I use Mealou and Hauzer."
        let rejected = "You use Mealou and Hauzer."
        model.replies[input] = rejected
        let processor = PostProcessor(model: model, rules: rules, terms: ["Mealou", "Hauzer"])
        let outcome = processor.run(input, language: "en", before: "Earlier sentence.")
        equal(outcome.text, input)
        let call = entries.first { $0["stage"] as? String == "cleanupCall" }
        equal(call?["input"] as? String, input)
        equal(call?["output"] as? String, rejected, "raw rejected model output is retained separately")
        equal(call?["before"] as? String, "Earlier sentence.")
        let guardEntry = entries.first { $0["stage"] as? String == "cleanupValidation" }
        equal(guardEntry?["output"] as? String, input)
        equal(guardEntry?["kind"] as? String, "deterministic")
        entries = []
        model.replies = [:]
        for _ in 0..<24 { _ = processor.run(input, language: "en") }
        equal(entries.filter { $0["stage"] as? String == "cleanupCall" }.count, 24, "successful evidence has no failure-diagnostic cap")
        let long = String(repeating: "word ", count: 1200)
        ReviewTrace.record("recognition", ["output": long])
        equal(entries.last?["output"] as? String, long, "no 4096-character truncation")
    }

    static func diagnosticTests(_ rules: CleanupRules) {
        let source = "I use Mealou and Hauzer."
        let attempted = "You use Mealou and Hauzer."
        let model = FakeModel()
        model.replies[source] = attempted
        let processor = PostProcessor(model: model, rules: rules, terms: ["Mealou", "Hauzer"])
        let rejected = processor.run(source, language: "en")
        equal(rejected.status, .kept)
        equal(rejected.text, source)
        equal(rejected.diagnostic?.attempted, attempted)
        equal(rejected.diagnostic?.category, "guard")
        guard var oversized = rejected.diagnostic else { return }
        oversized.attempted = String(repeating: "x", count: 10_000)
        let bounded = oversized.json(part: 7)
        equal((bounded["attemptedResponse"] as? String)?.count, CleanupDiagnostic.textLimit)
        equal(bounded["truncated"] as? Bool, true)
        let many = PostProcessor.combine(original: source, parts: Array(repeating: rejected, count: 20)).summary
        equal((many["diagnostics"] as? [[String: Any]])?.count, 16)
        equal(many["diagnosticsOmitted"] as? Int, 4)
        var journal = CleanupDiagnosticJournal()
        journal.record(rejected.diagnostic, request: "live")
        journal.record(nil, request: "live")
        var summary: [String: Any] = ["status": "cleaned"]
        journal.annotate(&summary, request: "live")
        equal((summary["diagnostics"] as? [[String: Any]])?.first?["attemptedResponse"] as? String, attempted,
              "superseded live rejection reaches the final run")
        equal(summary["status"] as? String, "cleaned")
        for _ in 0..<20 { journal.record(rejected.diagnostic, request: "live") }
        journal.discard("older")
        journal.annotate(&summary, request: "live")
        equal((summary["diagnostics"] as? [[String: Any]])?.count, 16)
        equal(summary["diagnosticsOmitted"] as? Int, 5)
        journal.record(nil, request: "new")
        var fresh: [String: Any] = [:]
        journal.annotate(&fresh, request: "new")
        expect(fresh.isEmpty, "no cross-recording diagnostic leakage")
        journal.record(rejected.diagnostic, request: "new")
        journal.discard("new")
        journal.annotate(&fresh, request: "new")
        expect(fresh.isEmpty, "completed recording releases its journal")
    }

    static func profanityTests(_ rules: CleanupRules) {
        for (language, source, expected) in [
            ("en", "This fucking build is broken.", "This build is broken."),
            ("en", "What the fuck did you change?", "What did you change?"),
            ("en", "This is bullshit.", "This is nonsense."),
            ("en", "You fucked up the configuration.", "You messed up the configuration."),
            ("en", "Fuck!", ""),
            ("en", "Fuck damn!", ""),
            ("en", "Damn, this is broken!", "This is broken!"),
            ("en", "Fix Hauzer and Mealou, for fuck's sake.", "Fix Hauzer and Mealou."),
            ("en", "Do not fucking delete 3 backups.", "Do not delete 3 backups."),
            ("nl", "Dit werkt verdomme niet.", "Dit werkt niet."),
            ("nl", "Haal die kutmelding weg.", "Haal die melding weg."),
            ("fr", "Ce putain de serveur ne marche pas.", "Ce serveur ne marche pas."),
            ("de", "Dieser verdammte Build ist kaputt.", "Dieser Build ist kaputt."),
            ("es", "Este puto servidor no funciona.", "Este servidor no funciona."),
            ("es", "Arregla esta mierda de código.", "Arregla este código."),
            ("pt-BR", "Esse maldito servidor não funciona.", "Esse servidor não funciona."),
            ("it", "Questo cazzo di server non funziona.", "Questo server non funziona."),
            ("ja", "このクソサーバーは動かない。", "このサーバーは動かない。"),
            ("ar", "هذا الخادم اللعين لا يعمل.", "هذا الخادم لا يعمل."),
            ("hi", "यह साला सर्वर काम नहीं करता।", "यह सर्वर काम नहीं करता।"),
            ("en", "Fix the fucking test for \"a  b\".", "Fix the test for \"a  b\"."),
        ] {
            equal(ProfanityFilter.clean(source, language: language), expected, language)
        }
        expect(SpeechRouting.cohereLanguages.isSubset(of: ProfanityFilter.languages), "lists cover every Cohere language")
        for source in ["Assume the class passes. Scunthorpe is a town.", "Open /tmp/fuck/file.",
                       "The word \"fuck\" is quoted.", "The word 'fuck' is quoted.",
                       "Keep `fuck()` unchanged.", "This is ridiculous. I hate this design."] {
            equal(ProfanityFilter.clean(source, language: "en"), source)
        }
        equal(ProfanityFilter.clean("Fuck is a project name.", language: "en", terms: ["Fuck"]), "Fuck is a project name.")
        equal(ProfanityFilter.clean("Fuck", language: "unknown"), "Fuck", "no cross-language guessing")
        let model = FakeModel(); model.filtersProfanity = true
        let processor = PostProcessor(model: model, rules: rules, terms: ["Mealou", "Hauzer"])
        let source = "This fucking build is broken."
        model.replies["This build is broken."] = "This build is broken."
        equal(processor.run(source, language: "en").text, "This build is broken.")
        equal(model.calls.last?.text, "This build is broken.", "Qwen receives already filtered text")
        model.replies = [:]
        model.delay = 2
        let timed = PostProcessor(model: model, rules: rules, terms: [], timeout: 1, clock: { model.now })
        let failed = timed.run(source, language: "en")
        model.delay = 0
        equal(failed.text, "This build is broken.", "model failure retains mechanical removal")
        equal(failed.diagnostic?.source, source)
        model.replies["Mealou is broken."] = "Milu is broken."
        let name = processor.run("Mealou is fucking broken.", language: "en")
        equal(name.text, "Mealou is broken.")
        equal(name.reason, "dictionary-reference")
        model.replies["This build is broken."] = source
        equal(processor.run(source, language: "en").text, "This build is broken.", "Qwen cannot restore known swearing")
        model.filtersProfanity = false
        model.replies[source] = source
        equal(processor.run(source, language: "en").text, source, "off preserves ordinary cleanup")
        equal(processor.run("Ce serveur est cassé.", language: "fr").reason, "language")
        let split = ProfanityFilter.splitReference("Reference: Mealou, Hauzer\nLanguage: en\n")
        equal(split.prefix, "Reference: Mealou, Hauzer\n"); equal(split.language, "Language: en\n")
        let splitOnlyLang = ProfanityFilter.splitReference("Language: nl\n")
        equal(splitOnlyLang.prefix, ""); equal(splitOnlyLang.language, "Language: nl\n")
        let splitPlain = ProfanityFilter.splitReference("Reference: Mealou\n")
        equal(splitPlain.prefix, "Reference: Mealou\n"); equal(splitPlain.language, "")
    }

    static func postProcessingTests(_ rules: CleanupRules) throws {
        let model = FakeModel()
        let processor = PostProcessor(model: model, rules: rules, terms: ["Qwen"], clock: { model.now })
        model.replies = ["using quen for this": "Using Qwen for this.", "my plan is ready": "Your plan is ready.",
                         "what time is it": "<think>\n\n</think>\n\nIt is three o'clock."]
        var o = processor.run("using quen for this", language: "en")
        equal(o.status, .cleaned); equal(o.text, "Using Qwen for this.")
        equal(model.calls.last?.reference, "Reference: Qwen\n")
        o = processor.run("my plan is ready", language: "en")
        equal(o.status, .kept); equal(o.text, "my plan is ready"); equal(o.reason, "person")
        o = processor.run("what time is it", language: "en")
        equal(o.status, .kept); equal(o.text, "what time is it")
        o = processor.run("Already fine.", language: "en")
        equal(o.status, .unchanged)
        let calls = model.calls.count
        o = processor.run("Guten Morgen", language: "de")
        equal(o.status, .skipped); equal(model.calls.count, calls, "unsupported language: no model call")
        // No time limit: a slow reply is still used.
        equal(PostProcessor.timeout, .infinity)
        model.delay = 5
        o = processor.run("using quen for this", language: "en")
        equal(o.status, .cleaned); equal(o.text, "Using Qwen for this.")
        // An explicit limit (operator-stt clean's "timeout"): a slow model gives up at the
        // deadline and the transcript stays.
        let limited = PostProcessor(model: model, rules: rules, terms: ["Qwen"], timeout: 1.5, clock: { model.now })
        model.delay = 1.6
        o = limited.run("using quen for this", language: "en")
        equal(o.status, .timeout); equal(o.text, "using quen for this")
        expect(o.seconds >= 1.5, "timeout measured")
        model.delay = 0

        // Combining parts: the original stays unless a part was cleaned.
        func part(_ text: String, _ status: PostOutcome.Status) -> PostOutcome { PostOutcome(text: text, status: status, reason: "", seconds: 0.1) }
        var combined = PostProcessor.combine(original: "a b. c d.", parts: [part("A b.", .cleaned), part("c d.", .kept)])
        equal(combined.text, "A b. c d."); equal(combined.status, .kept)
        equal((combined.summary["parts"] as? [String: Int]) ?? [:], ["cleaned": 1, "kept": 1])
        combined = PostProcessor.combine(original: "a b. c d.", parts: [part("a b.", .unchanged), part("c d.", .timeout)])
        equal(combined.text, "a b. c d."); equal(combined.status, .timeout)
        combined = PostProcessor.combine(original: "same", parts: [part("same", .cleaned)])
        equal(combined.status, .unchanged, "no cleaned status without an original-text change")
        combined = PostProcessor.combine(original: "x", parts: [])
        equal(combined.status, .skipped)

        // Pause transcription: each part is cleaned when it is decoded, with the cleaned parts
        // before it as context; the tail is cleaned at the stop.
        let rate = Pause.rate
        var recording = [Int16](repeating: 500, count: rate * 5) + [Int16](repeating: 0, count: rate)
        func read(_ start: Int, _ end: Int?) throws -> [Int16] {
            let stop = min(end ?? recording.count, recording.count)
            return start < stop ? Array(recording[start..<stop]) : []
        }
        var texts = ["first part here", "second part here", "the tail"]
        func decode(_ s: [Int16]) throws -> Decoded {
            Decoded(text: texts.removeFirst(), duration: Double(s.count) / Double(rate), vocabulary: [],
                    info: ContextInfo(tokens: 0, promptTokens: 0, reason: ""), language: "en")
        }
        model.calls = []
        model.replies = ["first part here": "First part here.", "second part here": "Second part, here.", "the tail": "The tail."]
        let polish: Polish = { decoded, before in processor.run(decoded.text, language: decoded.language, before: before) }
        var request: [String: Any] = ["requestId": "p", "model": "whisper-turbo", "language": "en", "dictionary": [Any](),
                                      "context": "", "endSeconds": 6, "cutSample": 90400]
        let cache = PauseCache()
        try cache.prepare(request, read: read, decode: decode, polish: polish)
        equal(cache.polished.map(\.text), ["First part here."])
        recording += [Int16](repeating: 600, count: rate * 5) + [Int16](repeating: 0, count: rate)
        request["endSeconds"] = 12; request["cutSample"] = 186400
        try cache.prepare(request, read: read, decode: decode, polish: polish)
        equal(model.calls.map(\.before), ["", "First part here."])
        recording += [Int16](repeating: 700, count: rate)
        let finished = try cache.finish(request, read: read, decode: decode, polish: polish)
        equal(model.calls.count, 3, "the tail is cleaned at the stop")
        equal(model.calls.last?.before, "First part here. Second part, here.")
        let outcomes = finished?.2 ?? []
        equal(outcomes.map(\.text), ["First part here.", "Second part, here.", "The tail."])
        equal(PostProcessor.combine(original: "x", parts: outcomes).text, "First part here. Second part, here. The tail.")

        // A part prepared without post-processing (the model was still loading): no outcomes, so
        // the worker cleans the whole text at the stop instead.
        texts = ["first part here", "the tail"]
        recording = [Int16](repeating: 500, count: rate * 5) + [Int16](repeating: 0, count: rate) + [Int16](repeating: 700, count: rate)
        request["endSeconds"] = 6; request["cutSample"] = 90400
        let late = PauseCache()
        try late.prepare(request, read: read, decode: decode)
        let lateResult = try late.finish(request, read: read, decode: decode, polish: polish)
        expect(lateResult != nil && lateResult!.2 == nil, "partly polished parts are not combined")
    }

    static func qwenTokenizerTests(_ worker: URL, _ dirs: [(String, URL)]) throws {
        let sparse = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: sparse, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sparse) }
        let json = #"{"model":{"vocab":{"a":0,"b":2},"merges":[]},"added_tokens":[{"id":2,"content":"c"},{"id":1000000000,"content":"d"}]}"#
        try Data(json.utf8).write(to: sparse.appendingPathComponent("tokenizer.json"))
        let bpe = try ByteLevelBPE(directory: sparse)
        equal(bpe.bytes(0), Array("a".utf8))
        equal(bpe.bytes(1), [])
        equal(bpe.bytes(-1), [])
        equal(bpe.bytes(2), Array("c".utf8))
        equal(bpe.bytes(1_000_000_000), Array("d".utf8))
        let fixture = worker.deletingLastPathComponent().appendingPathComponent("Tests/Fixtures/qwen-tokenizer.json")
        guard let json = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture)) as? [String: Any],
              let texts = json["texts"] as? [String], let ids = json["ids"] as? [String: [[Int]]] else {
            expect(false, "qwen-tokenizer.json unreadable"); return
        }
        for (key, dir) in dirs {
            guard let expected = ids[key] else { continue }
            let tokenizer = try QwenTokenizer(directory: dir)
            for (text, want) in zip(texts, expected) {
                // By design, markup in dictated text stays text (Hugging Face turns it into
                // special tokens): it must round-trip without special ids.
                if text.contains("<|") || text.contains("think>") {
                    let ids = tokenizer.encode(text)
                    let think = try tokenizer.token("<think>")
                    equal(tokenizer.decode(ids), text, "\(key) markup stays text")
                    expect(!ids.contains(tokenizer.imStart) && !ids.contains(tokenizer.imEnd) && !ids.contains(think),
                           "\(key) markup became special tokens")
                    continue
                }
                equal(tokenizer.encode(text), want, "\(key) encode \(String(reflecting: text))")
                equal(tokenizer.decode(want), text.precomposedStringWithCanonicalMapping, "\(key) decode \(String(reflecting: text))")
            }
        }
    }

    /// Gemma 4's vocabulary has pieces that differ only by canonical equivalence (";" and the Greek
    /// question mark U+037E, "·" and U+0387, "é" and "e" + U+0301): as `String` keys they are one
    /// key. Three more differ only by a leading U+FEFF, which `JSONSerialization` drops. One piece
    /// of each pair was lost, a different one in different launches. All text is compared here by
    /// code points, because `String`'s `==` calls such pairs equal.
    static func gemmaTokenizerTests(_ dirs: [(String, URL)]) throws {
        func write(_ json: String) throws -> URL {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(json.utf8).write(to: dir.appendingPathComponent("tokenizer.json"))
            return dir
        }
        // ExactJSON: escapes, surrogate pairs, members in order, a key twice, no key merging.
        let exact = try ExactJSON(Data(#"\#u{FEFF} {"a":[1,-2,3.5,true,null,{}],"\u00e9":"\ud83d\ude00\n\"\\\/\ud800x","e\u0301":[],"\ufeffk":7,"k":8,"k":9}\#n"#.utf8))
        equal(exact.members?.map { $0.key.map(\.value) }, [[0x61], [0xE9], [0x65, 0x301], [0xFEFF, 0x6B], [0x6B], [0x6B]])
        equal(exact["a"]?.elements?.map { $0.integer }, [1, -2, nil, nil, nil, nil])
        equal(exact["\u{E9}"]?.scalars?.map(\.value), [0x1F600, 0x0A, 0x22, 0x5C, 0x2F, 0xFFFD, 0x78])
        equal(exact["k"]?.integer, 8); equal(exact["\u{FEFF}k"]?.integer, 7); equal(exact["missing"]?.integer, nil)
        for bad in ["", "{", #"{"a":1,}"#, #"{"a" 1}"#, "[1 2]", #""\x""#, #""\u12""#, "\"open", "nul", "{} {}", String(repeating: "[", count: 300),
                    // Control characters must be escaped.
                    "\"a\nb\"", "\"a\tb\"", "\"\u{0}\"", "\"\u{1F}\"", "{\"a\rb\":1}",
                    // \u takes exactly four hexadecimal digits.
                    #""\u+041""#, #""\u-041""#, #""\u 041""#, #""\u00g1""#, #""\u0x41""#, #""\ud83d\u+e00""#,
                    // RFC 8259 numbers.
                    "+1", "01", "-01", "00", "NaN", "Infinity", "-Infinity", "nan", "1.", ".5", "-.5", "1e", "1e+", "-", "0x10", "1.5.5", "1_000", "[1,+2]"] {
            expect((try? ExactJSON(Data(bad.utf8))) == nil, "invalid JSON accepted: \(String(reflecting: bad.prefix(12)))")
        }
        for (good, whole): (String, Int?) in [("0", 0), ("-0", 0), ("10", 10), ("-7", -7), ("9223372036854775807", Int.max), ("9223372036854775808", nil),
                                              ("1.5", nil), ("-0.5", nil), ("1e5", nil), ("1E-5", nil), ("-1.25e+3", nil), ("0e0", nil)] {
            let value = try? ExactJSON(Data(good.utf8))
            expect(value != nil, "valid number rejected: \(good)")
            equal(value?.integer, whole, "number \(good)")
        }
        equal(try ExactJSON(Data(#""\u0041\u00e9\u00E9\t""#.utf8)).scalars?.map(\.value), [0x41, 0xE9, 0xE9, 0x09])

        // A corrupt tokenizer.json throws; it must not crash the worker or allocate by a wild id.
        func loads(vocab: String = #""a":0"#, added: String = "") -> Bool {
            let json = #"{"model":{"vocab":{\#(vocab),"<bos>":1,"<|turn>":2,"<turn|>":3,"<eos>":4},"merges":[]},"added_tokens":[\#(added)]}"#
            guard let dir = try? write(json) else { return false }
            defer { try? FileManager.default.removeItem(at: dir) }
            do { _ = try GemmaTokenizer(directory: dir); return true } catch is TokenizerError { return false } catch { return false }
        }
        expect(loads(), "the small vocabulary loads")
        expect(loads(added: #"{"id":5,"content":"<x>"}"#), "an added token after the vocabulary loads")
        expect(loads(added: #"{"id":0,"content":"<x>"}"#), "an added token inside the vocabulary loads")
        for id in ["-1", "-2", "-9223372036854775808", "9223372036854775807", "9223372036854775808", "99999999999999999999999", "2147483647",
                   "2147483648", "4294967296", "1000000", "5", "1.5", "0.0", "1e2", "\"0\"", "null", "true", "[0]", "{}"] {
            expect(!loads(vocab: "\"a\":\(id)"), "vocabulary id \(id) accepted")
            expect(!loads(added: "{\"id\":\(id),\"content\":\"<x>\"}") || id == "5", "added token id \(id) accepted")
        }
        expect(!loads(added: #"{"content":"<x>"}"#) && !loads(added: #"{"id":5}"#) && !loads(added: #"{"id":5,"content":7}"#) && !loads(added: "7"),
               "an added token without id or content accepted")
        // Only negative ids: no count below zero.
        for json in [#"{"model":{"vocab":{"a":-2},"merges":[]}}"#, #"{"model":{"vocab":{"a":-2,"b":-9223372036854775808},"merges":[]},"added_tokens":[]}"#,
                     #"{"model":{"vocab":{},"merges":[]},"added_tokens":[{"id":9223372036854775807,"content":"<bos>"}]}"#,
                     #"{"model":{"vocab":{},"merges":[]}}"#, #"{"model":{"vocab":[],"merges":[]}}"#, #"{"model":{"vocab":{"a":0},"merges":[]},"added_tokens":{}}"#] {
            let dir = try write(json)
            defer { try? FileManager.default.removeItem(at: dir) }
            do { _ = try GemmaTokenizer(directory: dir); expect(false, "corrupt tokenizer accepted: \(json.prefix(60))") }
            catch is TokenizerError { expect(true, "") } catch { expect(false, "not a TokenizerError: \(error)") }
        }

        func same(_ got: String?, _ want: String, _ what: String) {
            equal(got?.unicodeScalars.map(\.value), want.unicodeScalars.map(\.value), what)
        }
        // The JSON is text with \u escapes: a Swift dictionary could not hold these keys.
        let pieces: [(json: String, text: String)] = [
            (";", ";"), (#"\u037e"#, "\u{37E}"), (#"\u00b7"#, "\u{B7}"), (#"\u0387"#, "\u{387}"),
            (#"\u00e9"#, "\u{E9}"), ("e", "e"), (#"\u0301"#, "\u{301}"), (#"e\u0301"#, "e\u{301}"),
            (#"\u2581"#, "\u{2581}"), ("a", "a"), ("a;", "a;"), (#"a\u037e"#, "a\u{37E}"),
            (#"\u2581\u0301"#, "\u{2581}\u{301}"), (#"\u212b"#, "\u{212B}"), (#"\u00c5"#, "\u{C5}"),
            // JSONSerialization drops a U+FEFF that starts a string, escaped or as the file's own bytes.
            ("#", "#"), ("\u{FEFF}#", "\u{FEFF}#"), ("//", "//"), (#"\ufeff//"#, "\u{FEFF}//"), (#"\ufeff"#, "\u{FEFF}"), ("/", "/"),
        ]
        let bytes = (0..<256).map { String(format: "<0x%02X>", $0) }
        let vocab = (pieces.map(\.json) + bytes).enumerated().map { "\"\($1)\":\($0)" }.joined(separator: ",")
        let first = pieces.count + bytes.count
        let added = ["<bos>", "<|turn>", "<turn|>", "<eos>"].enumerated()
            .map { #"{"id":\#(first + $0),"content":"\#($1)"}"# }.joined(separator: ",")
        let merged = [("e", #"\u0301"#), ("a", ";"), ("a", #"\u037e"#), (#"\u2581"#, #"\u0301"#), ("/", "/"), (#"\ufeff"#, "//")]
        let layouts = [
            ("pair merges", merged.map { #"["\#($0.0)","\#($0.1)"]"# }),
            ("line merges", merged.map { #""\#($0.0) \#($0.1)""# }),
        ]
        // (text, ids): each piece of a pair has its own id, also inside a merge.
        let texts: [(String, [Int])] = [
            (";", [0]), ("\u{37E}", [1]), ("\u{B7}", [2]), ("\u{387}", [3]), ("\u{E9}", [4]), ("e\u{301}", [7]),
            ("a;", [10]), ("a\u{37E}", [11]), ("\u{212B}", [13]), ("\u{C5}", [14]),
            ("e;\u{37E}\u{B7}\u{387}\u{E9}e\u{301} a; a\u{37E}", [5, 0, 1, 2, 3, 4, 7, 8, 10, 8, 11]),
            // A space before a combining mark is one Character; the normalizer still replaces it.
            (" \u{301}", [12]),
            // No piece: UTF-8 byte fallback.
            ("z\u{20AC}", [0x7A, 0xE2, 0x82, 0xAC].map { pieces.count + $0 }),
            ("#", [15]), ("\u{FEFF}#", [19, 15]), ("//", [17]), ("\u{FEFF}//", [18]), ("#\u{FEFF}//#", [15, 18, 15]),
        ]
        for (layout, merges) in layouts {
            let json = #"{"model":{"vocab":{\#(vocab)},"merges":[\#(merges.joined(separator: ","))]},"added_tokens":[\#(added)]}"#
            let dir = try write(json)
            defer { try? FileManager.default.removeItem(at: dir) }
            // Every load gives the same tokenizer.
            for load in 0..<25 {
                let tokenizer = try GemmaTokenizer(directory: dir)
                for (id, piece) in pieces.enumerated() {
                    same(tokenizer.piece(id), piece.text, "\(layout), load \(load): piece \(id)")
                    equal(try tokenizer.token(piece.text), id, "\(layout), load \(load): id of piece \(id)")
                }
                for (id, byte) in bytes.enumerated() { same(tokenizer.piece(pieces.count + id), byte, "\(layout): byte piece \(id)") }
                equal(tokenizer.piece(first + 4), nil); equal(tokenizer.piece(-1), nil)
                equal([tokenizer.bosToken, tokenizer.turnStart, tokenizer.turnEnd, tokenizer.endOfText], [first, first + 1, first + 2, first + 3])
                for (text, ids) in texts {
                    let what = "\(layout), load \(load): \(text.unicodeScalars.map { String($0.value, radix: 16) })"
                    equal(tokenizer.encode(text), ids, "encode \(what)")
                    same(tokenizer.decode(ids), text, "decode \(what)")
                }
            }
        }

        // The cached models: every id of the 262,144 keeps the exact piece of tokenizer.json.
        for (key, dir) in dirs {
            let root = try ExactJSON(Data(contentsOf: dir.appendingPathComponent("tokenizer.json")))
            guard let vocab = root["model"]?["vocab"]?.members else { expect(false, "\(key) tokenizer.json unreadable"); continue }
            equal(vocab.count, 262_144, "\(key) vocabulary size")
            equal(Set(vocab.map(\.key)).count, 262_144, "\(key) pieces that differ by code points")
            equal(Set(vocab.compactMap(\.value.integer)), Set(0..<262_144), "\(key) ids")
            let system = CleanupPrompt.system
            var prompt: [Int]?
            for load in 0..<3 {
                let tokenizer = try GemmaTokenizer(directory: dir)
                var wrong = 0
                for (piece, id) in vocab {
                    guard let id = id.integer, let got = tokenizer.piece(id), got.unicodeScalars.elementsEqual(piece),
                          (try? tokenizer.token(String(piece))) == id else { wrong += 1; continue }
                }
                equal(wrong, 0, "\(key), load \(load): pieces that lost their id or their code points")
                // The three pieces whose twin starts with U+FEFF.
                for (id, text) in [(236_865, "#"), (135_260, "\u{FEFF}//"), (140_291, "\u{FEFF}<?")] {
                    same(tokenizer.piece(id), text, "\(key), load \(load): piece \(id)")
                    equal(tokenizer.encode(text), [id], "\(key), load \(load): encode piece \(id)")
                    same(tokenizer.decode([id]), text, "\(key), load \(load): decode piece \(id)")
                }
                equal(tokenizer.encode(";"), [236_793], "\(key), load \(load): the semicolon")
                equal(tokenizer.encode("\u{37E}"), [248_374], "\(key), load \(load): the Greek question mark")
                same(tokenizer.decode([236_793]), ";", "\(key), load \(load): decode the semicolon")
                same(tokenizer.decode([248_374]), "\u{37E}", "\(key), load \(load): decode the Greek question mark")
                same(tokenizer.decode(tokenizer.encode("a; b\u{37E} c\u{B7}d\u{387} caf\u{E9} cafe\u{301}")),
                     "a; b\u{37E} c\u{B7}d\u{387} caf\u{E9} cafe\u{301}", "\(key), load \(load): pairs round-trip")
                let ids = tokenizer.encode(system)
                expect(system.unicodeScalars.contains(";"), "the system prompt has a semicolon")
                same(tokenizer.decode(ids), system, "\(key), load \(load): the system prompt round-trips")
                expect(!ids.contains(248_374), "\(key), load \(load): a Greek question mark in the system prompt")
                equal(ids.filter { tokenizer.piece($0)?.unicodeScalars.contains(";") == true }.count,
                      system.unicodeScalars.filter { $0 == ";" }.count, "\(key), load \(load): semicolon tokens in the system prompt")
                if let prompt { equal(ids, prompt, "\(key), load \(load): the same system prompt tokens") }
                prompt = ids
            }
            // The same in every launch: test-whisper.sh compares this line between runs of the checks.
            var hash: UInt64 = 0xcbf29ce484222325
            for id in prompt ?? [] { hash = (hash ^ UInt64(id)) &* 0x100000001b3 }
            print("whisper-checks: \(key) system prompt: \(prompt?.count ?? 0) tokens, fnv \(String(hash, radix: 16))")
        }
    }

    // MARK: Streamed recordings

    // MARK: Operator server (Server/ServerClient.swift)

    static func decisionContextTests() {
        // Operator Dev's decisionContext: the Before line and a 0.5 threshold; switching back restores both.
        let before = DecisionPrompt.parts
        expect(DecisionPrompt.useContext(true), "context on changes the prompt")
        expect(DecisionPrompt.parts.contains("before") && DecisionPrompt.threshold == 0.5, "Before line and 0.5")
        expect(!DecisionPrompt.useContext(true), "a second on changes nothing")
        let line = DecisionPrompt.user("Ask Quinn to run it.", [("Quinn", "", [("Qwen", "")])], app: nil, before: "The model runs commands.")
        expect(line.hasPrefix("Before: The model runs commands.\nText: Ask Quinn to run it.\n"), "Before line: \(line)")
        expect(!DecisionPrompt.user("Hi.", [], app: nil, before: "").contains("Before:"), "no Before line without earlier text")
        let long = (1...80).map { "w\($0)" }.joined(separator: " ")
        expect(DecisionPrompt.user("Hi.", [], app: nil, before: long).hasPrefix("Before: w21 "), "the last 60 words")
        expect(DecisionPrompt.fixedPrefix().contains { if case .text(let t) = $0 { return t.contains("Before: My colleague Gwen") } else { return false } }, "examples with a Before line")
        expect(DecisionPrompt.useContext(false) && !DecisionPrompt.parts.contains("before") && DecisionPrompt.threshold == 0.3, "context off restores")
        equal(DecisionPrompt.parts, before)
    }

    static func serverTests() {
        equal(ServerClient.address("gpuhost:12330")?.absoluteString, "ws://gpuhost:12330")
        equal(ServerClient.address("wss://product.example")?.absoluteString, "wss://product.example")
        expect(ServerClient.address("a:1,b:2") == nil, "lists are rejected")
        expect(ServerClient.address(["a:1", "b:2"]) == nil, "arrays are rejected")
        expect(ServerClient.address(nil) == nil, "no endpoint")
        // The server's key for a prefilled prefix (server/engine/operator_server/common.py, server/engine/test_protocol.py).
        equal(ServerClient.prefixHash([1, 2, 3]), "4636993d3e1da4e9d6b8f87b79e8f7c6")
        // Not configured: every call fails at once, so the worker runs it on this Mac.
        let client = ServerClient(sessions: SessionAudio())
        let started = Date()
        if case .success = client.transcribe([0, 0.5], language: "en") { expect(false, "transcribe without a server") }
        if case .success = client.detect([0], minimumFrames: 1000) { expect(false, "detect without a server") }
        expect(Date().timeIntervalSince(started) < 0.5, "calls without a server waited")
        expect(!client.enabled && !client.isReady, "a new client is off")
        // Test connection: off without addresses; an address that refuses says so, and no GPU call follows.
        let tested = DispatchSemaphore(value: 0)
        var off: [String: Any] = [:]
        client.test(id: "off") { off = $0; tested.signal() }
        _ = tested.wait(timeout: .now() + 2)
        equal(off["error"] as? String, "No server address to test.")
        var refused: [String: Any] = [:]
        ServerTest.run(address: ServerClient.address("127.0.0.1:9")!, token: "x", run: ServerTest.Run()) { refused = $0 }
        let entry = refused["address"] as? [String: Any]
        expect(entry?["ok"] == nil && (entry?["error"] as? String)?.isEmpty == false, "a refused address")
        expect(refused["gpu"] == nil && refused["done"] as? Bool == true, "no GPU call without a working address")
        client.cancelTest(id: "queued")
        let unexpected = DispatchSemaphore(value: 0)
        client.test(id: "queued") { _ in unexpected.signal() }
        expect(unexpected.wait(timeout: .now() + 0.1) == .timedOut, "dismissal before queued start suppresses the test")
        let cancelled = ServerTest.Run()
        cancelled.cancel()
        var updates = 0
        ServerTest.run(address: ServerClient.address("127.0.0.1:9")!, token: "x", run: cancelled) { _ in updates += 1 }
        equal(updates, 0, "a cancelled test emits nothing")
        // A loopback peer accepts the upgrade but never answers. Dismissal must unblock receive,
        // close the socket promptly and suppress the final event, rather than wait for timeout.
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        expect(bound == 0 && listen(listener, 1) == 0, "loopback listener")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        let accepted = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let peer = accept(listener, nil, nil)
            defer { if peer >= 0 { close(peer) } }
            accepted.signal()
            _ = release.wait(timeout: .now() + 4)
        }
        let active = ServerTest.Run()
        let endpoint = URL(string: "ws://127.0.0.1:\(UInt16(bigEndian: local.sin_port))")!
        let results = LockedResults()
        DispatchQueue.global().async {
            ServerTest.run(address: endpoint, token: "fixture", run: active) { results.append($0) }
            finished.signal()
        }
        expect(accepted.wait(timeout: .now() + 2) == .success, "test connected")
        active.cancel()
        expect(finished.wait(timeout: .now() + 1) == .success, "closing cancels a blocked receive")
        release.signal()
        expect(!results.hasFinal, "no result arrives after cancellation")

        providerIsolationTests()
        lateCallTests()
    }

    /// A new destination must not adopt audio from an earlier recording, even
    /// if the audio pipe replays it or an old worker request arrives late.
    static func providerIsolationTests() {
        let fake = FakeServer()
        guard let port = fake.start() else { expect(false, "loopback server"); return }
        defer { fake.stop() }
        let audio = SessionAudio()
        let client = ServerClient(sessions: audio)
        audio.grew = { id, _ in client.grew(id) }
        audio.dropped = { client.dropped($0) }
        audio.receive(kind: 1, id: "openai", offset: 0, samples: [2, 4])
        let address = ServerClient.address("127.0.0.1:\(port)")!
        client.configure(.init(address: address, token: "fixture"))
        expect(client.waitForOutcome(3), "self-hosted connected")
        client.select("openai")
        client.prefill(prefix: [1], tokens: [:])
        if case .success = client.transcribe([0.3], language: "en") { expect(false, "unauthorized inline audio") }
        audio.receive(kind: 1, id: "local", offset: 0, samples: [3])
        audio.receive(kind: 1, id: "hosted", offset: 0, samples: [7])
        client.authorize("hosted")
        client.select("hosted")
        audio.receive(kind: 1, id: "hosted", offset: 1, samples: [8])
        let samples = [Float(7) / 32768, Float(8) / 32768]
        if case .success(let answer) = client.transcribe(samples, language: "en") {
            expect(answer.text == "ok", "self-hosted answered")
        } else { expect(false, "self-hosted failed") }
        client.configure(nil)
        expect(!client.mayUseServer, "off revokes access")
        client.configure(.init(address: address, token: "another-fixture"))
        expect(client.waitForOutcome(3), "second connection")
        if case .success = client.transcribe(samples, language: "en") { expect(false, "reused old authorization") }
        client.authorize("new")
        client.select("new")
        audio.receive(kind: 1, id: "new", offset: 0, samples: [9])
        if case .failure = client.transcribe([Float(9) / 32768], language: "en") { expect(false, "new dictation failed") }
        expect(fake.frames == ["hosted": 2, "new": 1], "only authorized audio, once")
        expect(!fake.receivedPrefix, "no remote cleanup")
        client.configure(nil)
        if case .success = client.transcribe(samples, language: "en") { expect(false, "offline must fall back") }
    }

    /// A late call runs on this Mac and the connection stays: the server is told to drop the call
    /// (`cancel`), and the next call goes to the server again. A second late call in a row drops
    /// the connection. A fake server on loopback answers pings and `transcribe`, never `detect`.
    static func lateCallTests() {
        let fake = FakeServer()
        guard let port = fake.start() else { expect(false, "fake Operator server"); return }
        let client = ServerClient(sessions: SessionAudio())
        client.configure(.init(address: ServerClient.address("127.0.0.1:\(port)")!, token: "fixture"))
        expect(client.waitForOutcome(3), "connected to the fake server")
        client.authorize("self-hosted")
        client.select("self-hosted")
        let started = Date()
        if case .failure(.timeout) = client.detect([0.1], minimumFrames: nil) {} else { expect(false, "detect times out") }
        expect(Date().timeIntervalSince(started) < 1.5, "the late call waited only its timeout")
        expect(client.isReady, "a late call keeps the connection")
        expect(fake.waitForCancels(1), "the server is told to drop the late call")
        equal(fake.cancels.first, fake.detects.first, "cancel names the late call")
        if case .success(let reply) = client.transcribe([0.1], language: "en") { equal(reply.text, "ok") } else { expect(false, "the next call goes to the server") }
        // An answer resets the count: one more late call keeps the connection, the second in a row drops it.
        _ = client.detect([0.1], minimumFrames: nil)
        expect(client.isReady, "one late call after an answer keeps the connection")
        _ = client.detect([0.1], minimumFrames: nil)
        expect(!client.isReady, "a second late call in a row drops the connection")
        client.configure(nil)
        fake.stop()
    }

    /// A loopback WebSocket server that speaks just enough of the Operator protocol.
    final class FakeServer: @unchecked Sendable {
        private let queue = DispatchQueue(label: "fake-operator-server")
        private var listener: NWListener?
        private let lock = NSLock()
        private var _cancels: [Int] = [], _detects: [Int] = []
        private var _frames = [String: Int]()
        private var _prefix = false
        var frames: [String: Int] { lock.withLock { _frames } }
        var receivedPrefix: Bool { lock.withLock { _prefix } }
        var cancels: [Int] { lock.lock(); defer { lock.unlock() }; return _cancels }
        var detects: [Int] { lock.lock(); defer { lock.unlock() }; return _detects }

        func start() -> UInt16? {
            let parameters = NWParameters.tcp
            parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
            guard let listener = try? NWListener(using: parameters, on: .any) else { return nil }
            self.listener = listener
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
            listener.newConnectionHandler = { [self] connection in
                connection.start(queue: queue)
                send(connection, ["type": "ready", "protocol": ServerClient.protocolVersion, "server": "fake"])
                receive(connection)
            }
            listener.start(queue: queue)
            guard ready.wait(timeout: .now() + 2) == .success else { return nil }
            return listener.port?.rawValue
        }

        func stop() { listener?.cancel() }

        func waitForCancels(_ count: Int) -> Bool {
            for _ in 0..<100 where cancels.count < count { Thread.sleep(forTimeInterval: 0.01) }
            return cancels.count >= count
        }

        private func send(_ connection: NWConnection, _ body: [String: Any]) {
            let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
            let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
            connection.send(content: try! JSONSerialization.data(withJSONObject: body), contentContext: context, completion: .idempotent)
        }

        private func receive(_ connection: NWConnection) {
            connection.receiveMessage { [self] data, context, _, error in
                guard error == nil else { return }
                let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                if metadata?.opcode == .binary, let data, data.count >= 10, data[0] == 1 {
                    let end = 2 + Int(data[1])
                    if data.count >= end + 8 {
                        let name = String(decoding: data[2..<end], as: UTF8.self)
                        lock.withLock { _frames[name, default: 0] += (data.count - end - 8) / 2 }
                    }
                }
                if metadata?.opcode == .text, let data, let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    let id = body["id"] as? Int
                    switch body["type"] as? String {
                    case "prefix": lock.withLock { _prefix = true }
                    case "ping": send(connection, ["type": "result", "id": id as Any])
                    case "transcribe": send(connection, ["type": "result", "id": id as Any, "text": "ok", "seconds": 0.01])
                    case "detect": lock.lock(); _detects.append(id ?? -1); lock.unlock()
                    case "cancel": lock.lock(); _cancels.append(body["call"] as? Int ?? -1); lock.unlock()
                    default: break
                    }
                }
                receive(connection)
            }
        }
    }

    final class LockedResults: @unchecked Sendable {
        private let lock = NSLock()
        private var fields: [[String: Any]] = []
        func append(_ value: [String: Any]) { lock.lock(); fields.append(value); lock.unlock() }
        var hasFinal: Bool { lock.lock(); defer { lock.unlock() }; return fields.contains { $0["done"] as? Bool == true } }
    }

    static func sessionTests() throws {
        let store = SessionAudio()
        let a = (0..<20000).map { Int16(truncatingIfNeeded: $0 * 7) }
        store.receive(kind: 1, id: "a", offset: 0, samples: Array(a[0..<8000]))
        store.receive(kind: 1, id: "a", offset: 8000, samples: Array(a[8000..<16000]))
        equal(store.count("a"), 16000)
        // A replay after a restart sends everything again from 0: nothing is duplicated.
        store.receive(kind: 1, id: "a", offset: 0, samples: Array(a[0..<8000]))
        store.receive(kind: 1, id: "a", offset: 4000, samples: Array(a[4000..<18000]))
        equal(store.count("a"), 18000)
        // A frame after a gap is ignored; the replay fills the gap later.
        store.receive(kind: 1, id: "a", offset: 19000, samples: Array(a[19000..<20000]))
        equal(store.count("a"), 18000)
        store.receive(kind: 1, id: "a", offset: 18000, samples: Array(a[18000..<20000]))
        equal(store.samples("a", to: 20000, timeout: 0), a, "streamed samples in order")
        equal(store.samples("a", from: 5, to: 9, timeout: 0), Array(a[5..<9]))
        // An unknown session starts only at offset 0.
        store.receive(kind: 1, id: "late", offset: 8000, samples: [1, 2])
        equal(store.count("late"), nil)
        // Waiting: samples that arrive during the wait are returned; a timeout returns what is there.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { store.receive(kind: 1, id: "b", offset: 0, samples: [1, 2, 3]) }
        equal(store.samples("b", to: 3, timeout: 5), [1, 2, 3], "waited for the samples")
        let started = Date()
        equal(store.samples("b", to: 10, timeout: 0.2), [1, 2, 3], "timeout returns what arrived")
        expect(Date().timeIntervalSince(started) >= 0.15, "did not wait")
        equal(store.samples("none", to: 1, timeout: 0.05), nil)
        // Drop frames and the session limit free memory.
        store.receive(kind: 2, id: "a", offset: 0, samples: [])
        equal(store.count("a"), nil)
        for i in 0..<6 { store.receive(kind: 1, id: "s\(i)", offset: 0, samples: [Int16(i)]) }
        equal(store.count("b"), nil, "oldest session evicted")
        equal(store.count("s5"), 1)
        equal(store.count("s1"), nil)

        // The Operator server finds a slice in a session (newest first) and hears about dropped sessions.
        let found = SessionAudio()
        var dropped: [String] = []
        found.dropped = { dropped.append($0) }
        let long = (0..<3000).map { Int16($0 * 7 - 9000) }
        found.receive(kind: 1, id: "x", offset: 0, samples: long)
        found.receive(kind: 1, id: "y", offset: 0, samples: [0, 0, 0, 0])
        equal(found.locate(Array(long[1000..<1400]))?.id, "x")
        equal(found.locate(Array(long[1000..<1400]))?.offset, 1000)
        equal(found.locate([0, 0])?.id, "y", "newest session first")
        equal(found.locate([9999]).map { $0.id }, nil)
        equal(found.locate([]).map { $0.id }, nil)
        equal(found.snapshot().map(\.id), ["x", "y"])
        found.receive(kind: 2, id: "x", offset: 0, samples: [])
        found.drop("y")
        found.drop("unknown")
        equal(dropped, ["x", "y"])

        // The wire format operator-native writes (native/Sources/OperatorNative/AudioStream.swift).
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { expect(false, "pipe"); return }
        var frame = Data([1, 3]) + Data("xyz".utf8)
        withUnsafeBytes(of: UInt32(7).littleEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(3).littleEndian) { frame.append(contentsOf: $0) }
        for s: Int16 in [-1, 2, -32768] { withUnsafeBytes(of: s.littleEndian) { frame.append(contentsOf: $0) } }
        frame += Data([2, 1]) + Data("q".utf8) + Data(repeating: 0, count: 8)
        _ = frame.withUnsafeBytes { write(fds[1], $0.baseAddress!, $0.count) }
        close(fds[1])
        var reader = FrameReader(fd: fds[0])
        let first = reader.next()
        equal(first?.kind, 1); equal(first?.id, "xyz"); equal(first?.offset, 7); equal(first?.samples, [-1, 2, -32768])
        let second = reader.next()
        equal(second?.kind, 2); equal(second?.id, "q"); equal(second?.samples, [])
        expect(reader.next() == nil, "end of stream")
        close(fds[0])
    }

    static func speechTests(_ cases: [String: Any]) {
        let rate = 16000
        func noise(_ seconds: Double, _ level: Double, _ seed: UInt64 = 0) -> [Float] {
            var g = Portable(1000 + seed)
            let n = Int(Double(rate) * seconds)
            let x = (0..<n).map { _ in g.normal() }
            var y = [Double](repeating: 0, count: n)
            for i in 0..<n {
                var s = 0.0
                for j in (i - 20)..<(i + 20) where j >= 0 && j < n { s += x[j] }
                y[i] = s / 40
            }
            let mean = y.reduce(0, +) / Double(n)
            let std = (y.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(n)).squareRoot()
            return y.map { Float($0 / std * level) }
        }
        func voice(_ seconds: Double, _ level: Double) -> [Float] {
            (0..<Int(Double(rate) * seconds)).map { i in
                let t = Double(i) / Double(rate)
                let m = sin(2 * Double.pi * 4 * t)
                return Float(sin(2 * Double.pi * 180 * t) * (m * m) * level * 1.4)
            }
        }
        func add(_ a: [Float], _ b: [Float]) -> [Float] { zip(a, b).map { $0 + $1 } }
        var click = noise(3, 0.002)
        for i in rate..<(rate + 800) { click[i] += Float(0.3) }
        let signals: [String: ([Float], Bool)] = [
            "silence": ([Float](repeating: 0, count: rate * 3), false), "empty": ([], false), "click": (click, false),
            "noise 0.0005": (noise(3, 0.0005), false), "noise 0.002": (noise(3, 0.002), false),
            "noise 0.006": (noise(3, 0.006), false), "noise 0.02": (noise(3, 0.02), false),
            "speech after pause": (noise(2, 0.003) + add(voice(0.3, 0.05), noise(0.3, 0.003, 1)), true),
            "speech without pause": (add(voice(2, 0.05), noise(2, 0.003)), true),
            "quiet speech": (noise(1, 0.0005) + add(voice(1, 0.006), noise(1, 0.0005, 1)), true),
        ]
        let golden = cases["speech_activity_tests"] as? [[Any]] ?? []
        equal(golden.count, signals.count, "speech activity test signals")
        for t in golden {
            let name = t[0] as! String
            guard let (audio, want) = signals[name] else { expect(false, "unknown signal \(name)"); continue }
            let bytes = audio.flatMap { withUnsafeBytes(of: $0.bitPattern.littleEndian, Array.init) }
            expect(audio.count == t[1] as! Int && fnv(bytes) == t[2] as! String, "\(name): generator differs from the fixture's")
            equal(t[3] as! Bool, want, "Python's answer for \(name)")
            equal(SpeechActivity.hasSpeech(audio), want, name)
        }
    }

    // MARK: Differential checks against the Python worker

    /// The fixture generator's PRNG (whisper/scripts/parity_cases.py at 5e90c6c): splitmix64,
    /// uniforms from the top 53 bits, Irwin-Hall normals. Bit for bit the same in both.
    struct Portable {
        var state: UInt64
        init(_ seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func uniform() -> Double { Double(next() >> 11) * (1.0 / 9007199254740992.0) }
        mutating func normal() -> Double {
            var s = 0.0
            for _ in 0..<12 { s += uniform() }
            return s - 6.0
        }
    }

    static func fnv(_ bytes: [UInt8]) -> String {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        for b in bytes { h = (h ^ UInt64(b)) &* 0x100_0000_01B3 }
        return String(format: "%016llx", h)
    }

    static func int16Bytes(_ samples: [Int16]) -> [UInt8] {
        samples.flatMap { withUnsafeBytes(of: $0.littleEndian, Array.init) }
    }

    static func gateSamples(seed: UInt64, n: Int, level: Double, amp: Double, click: Int) -> [Int16] {
        var g = Portable(seed)
        return (0..<n).map { i in
            var x = g.normal() * level
            if amp != 0 {
                let t = Double(i) / 16000
                let m = sin(2 * Double.pi * 4 * t)
                x += sin(2 * Double.pi * 180 * t) * (m * m) * amp
            }
            if click >= 0 && click <= i && i < click + 800 { x += 9000 }
            return Int16(max(-32768, min(32767, x.rounded(.toNearestOrEven))))
        }
    }

    static func differential(_ cases: [String: Any], _ vocabulary: Vocabulary, _ worker: URL, _ tokenizerDir: URL?) throws {
        section = "cleanup"
        let variants = (cases["cleanup_rules"] as! [String: [String: Any]]).mapValues(CleanupRules.init(json:))
        for c in cases["cleanup"] as! [[Any]] {
            let text = c[0] as! String, language = c[1] as! String, rules = variants[c[2] as! String]!
            let got = Cleanup.cleanTranscript(text, language: language, rules: rules)
            expect(got.scalars == (c[3] as! String).scalars, "\(String(reflecting: text)) [\(language), \(c[2])] got \(String(reflecting: got)) want \(String(reflecting: c[3]))")
        }
        section = "remove_fillers"
        for c in cases["remove_fillers"] as! [[Any]] {
            let got = String(Cleanup.removeFillers((c[0] as! String).scalars, c[1] as! [String]))
            expect(got.scalars == (c[2] as! String).scalars, "\(String(reflecting: c[0])) got \(String(reflecting: got)) want \(String(reflecting: c[2]))")
        }
        section = "filter_transcript"
        let fillerTable = (try? JSONSerialization.jsonObject(with: Data(contentsOf: worker.appendingPathComponent(
            "vendor/dictation_cleanup/data/filler_words.json")))) as? [String: [String]] ?? [:]
        for c in cases["filter_transcript"] as! [[String]] {
            let got = filterTranscript(c[0], c[1], nil, fillerTable)
            expect(got.scalars == c[2].scalars, "\(String(reflecting: c[0])) [\(c[1])] got \(String(reflecting: got)) want \(String(reflecting: c[2]))")
        }
        section = "vocabulary"
        func compareVocabulary(_ list: [[String: Any]], _ tokenizer: TokenCounter) throws {
            for c in list {
                let (prompt, words, info) = try vocabulary.promptDetails(
                    context: c["context"], words: c["words"], tokenizer: tokenizer, budget: c["budget"] as! Int, language: c["language"] as! String)
                let want = c["info"] as! [String: Any]
                let ok = prompt.scalars == (c["prompt"] as! String).scalars
                    && words.map(\.scalars) == (c["vocabulary"] as! [String]).map(\.scalars)
                    && info.tokens == want["tokens"] as! Int && info.promptTokens == want["promptTokens"] as! Int
                    && info.reason == want["reason"] as! String && (info.text ?? "").scalars == (want["text"] as! String).scalars
                expect(ok, "prompt got \(String(reflecting: prompt)) \(info.reason) want \(String(reflecting: c["prompt"]!)) \(want["reason"]!) for context \(String(reflecting: String((c["context"] as! String).prefix(120))))")
            }
        }
        try compareVocabulary(cases["vocabulary_chars"] as! [[String: Any]], Characters())
        for c in cases["vocabulary_errors"] as! [[Any]] {
            let want = c[1] as? String
            do {
                _ = try vocabulary.promptDetails(context: "", words: c[0], tokenizer: Characters(), budget: 223)
                expect(want == nil, "no error for \(c[0])")
            } catch {
                equal("\(error)", want ?? "no error", "error for \(c[0])")
            }
        }
        section = "collapse_loops"
        for c in cases["collapse_loops"] as! [[String]] {
            let got = WhisperOutput.collapseLoops(c[0])
            expect(got.scalars == c[1].scalars, "\(String(reflecting: c[0])) got \(String(reflecting: got)) want \(String(reflecting: c[1]))")
        }
        section = "transcription_text"
        for c in cases["transcription_text"] as! [[Any]] {
            let segments = (c[0] as! [[String: Any]]).map {
                segment(($0["start"] as! NSNumber).doubleValue, ($0["end"] as! NSNumber).doubleValue, ($0["avg_logprob"] as! NSNumber).doubleValue, $0["text"] as! String)
            }
            let got = WhisperOutput.transcriptionText(segments, duration: (c[1] as! NSNumber).doubleValue)
            expect(got.scalars == (c[2] as! String).scalars, "got \(String(reflecting: got)) want \(String(reflecting: c[2]))")
        }
        section = "speech_activity"
        for c in cases["speech_activity"] as! [[Any]] {
            let samples = gateSamples(seed: UInt64(c[0] as! Int), n: c[1] as! Int, level: (c[2] as! NSNumber).doubleValue,
                                      amp: (c[3] as! NSNumber).doubleValue, click: c[4] as! Int)
            expect(fnv(int16Bytes(samples)) == c[5] as! String, "case \(c[0]): generator differs from the fixture's")
            let audio = samples.map { Float($0) / 32768 }
            let seconds = SpeechActivity.speechSeconds(audio)
            expect(seconds == (c[6] as! NSNumber).doubleValue && SpeechActivity.hasSpeech(audio) == c[7] as! Bool,
                   "\(audio.count) samples: \(seconds) s, want \(c[6])")
        }
        // The fixture's "pause_boundary" cases test the former RMS silence check, which Silero
        // pause detection in operator-native replaced (2026-10-01); they are no longer run.
        section = "beam search"
        beamChecks(cases)
        section = "unicode"
        unicodeChecks(cases)
        guard let tokenizerDir else { return }
        section = "tokenizer"
        let tok = try WhisperTokenizer(directory: tokenizerDir)
        for c in cases["tokenizer_encode"] as! [[Any]] {
            let got = tok.encode(c[0] as! String)
            expect(got == c[1] as! [Int], "encode \(String(reflecting: c[0])) got \(got) want \(c[1])")
        }
        for c in cases["tokenizer_decode"] as! [[Any]] {
            let got = tok.decode(c[0] as! [Int])
            expect(got.scalars == (c[1] as! String).scalars, "decode \(c[0]) got \(String(reflecting: got)) want \(String(reflecting: c[1]))")
        }
        equal(tok.suppressTokens, cases["tokenizer_suppress"] as! [Int], "suppress tokens")
        equal(WhisperLanguages.codes, cases["languages"] as! [String], "language list")
        equal(Set(tok.languageToId.keys), Set(WhisperLanguages.codes), "tokenizer languages")
        section = "vocabulary with Whisper's tokenizer"
        let chars = cases["vocabulary_chars"] as! [[String: Any]]
        try compareVocabulary((cases["vocabulary_tokens"] as! [[String: Any]]).map { c in
            let input = chars[c["case"] as! Int]
            return c.merging(["context": input["context"]!, "words": input["words"]!, "language": input["language"]!, "budget": 223]) { $1 }
        }, tok)
    }

    /// The fake model of parity_cases.py: exact multiples of 1/8 that depend on the whole sequence.
    static func fakeRow(_ sequence: [Int], salt: Int, vocab: Int, first: Bool = false) -> [Float] {
        if first { return Array(fakeRow(sequence, salt: salt, vocab: vocab).dropLast()) + [-Float.infinity] }
        var h = 17 + salt
        for t in sequence { h = (h * 31 + t + 1) % 1_000_003 }
        return (0..<vocab).map { v in (h + v) % 11 == 0 ? -Float.infinity : -Float((h * (v + 7) * 13 + v * v * 5) % 64) / 8 }
    }

    static func beamChecks(_ cases: [String: Any]) {
        // A path that starts less likely but ends much better: beam search must find it.
        // Tokens: 0 = "said", 1 = "set", 2 = continuation, 3 = end.
        let table: [[Int]: [Float]] = [[9]: [-0.1, -0.3, -9, -9], [9, 0]: [-9, -9, -2.5, -9], [9, 1]: [-9, -9, -0.1, -9],
                                       [9, 0, 2]: [-9, -9, -9, -0.1], [9, 1, 2]: [-9, -9, -9, -0.1]]
        let found = BeamSearch.decode(initial: [9], beamSize: 2, eot: 3, maxSteps: 10, maxLength: 50,
                                      logprobs: { $0.map { table[$0] ?? [-9, -9, -9, 0] } }, rearrange: { _ in })
        equal(found.tokens, [1, 2], "beam keeps the less likely first word")
        expect(abs(found.sumLogprob - -0.5) < 1e-6, "sum \(found.sumLogprob)")
        equal(BeamSearch.top([1, 3, 3, -Float.infinity, 2], 3), [1, 2, 4], "top-k ties")

        for c in cases["beam_search"] as? [[String: Any]] ?? [] {
            let salt = c["salt"] as! Int, vocab = c["vsize"] as! Int, initial = c["initial"] as! [Int]
            // Simulated key/value cache: one token history per beam, reordered by rearrange().
            var cache: [[Int]]? = nil
            var consistent = true
            let got = BeamSearch.decode(
                initial: initial, beamSize: c["beamSize"] as! Int, patience: (c["patience"] as! NSNumber).doubleValue,
                eot: c["eot"] as! Int, maxSteps: c["maxSteps"] as! Int, maxLength: c["maxLength"] as! Int,
                logprobs: { sequences in
                    if let previous = cache {
                        for (i, s) in sequences.enumerated() where Array(s.dropLast()) != previous[i] { consistent = false }
                    }
                    cache = sequences
                    return sequences.map { fakeRow($0, salt: salt, vocab: vocab, first: $0.count == initial.count) }
                },
                rearrange: { sources in cache = sources.map { cache![$0] } })
            let want = c["tokens"] as! [Int]
            let wantSum = (c["sum"] as! NSNumber).floatValue
            expect(got.tokens == want && got.sumLogprob == wantSum && consistent,
                   "salt \(salt): got \(got.tokens) \(got.sumLogprob) want \(want) \(wantSum) cache \(consistent)")
        }
    }

    static func unicodeChecks(_ cases: [String: Any]) {
        func expand(_ ranges: Any?) -> Set<UInt32> {
            var set = Set<UInt32>()
            for r in ranges as? [[Int]] ?? [] { for c in r[0]...r[1] { set.insert(UInt32(c)) } }
            return set
        }
        let assigned = expand(cases["unicode_assigned"]).sorted()
        let props = cases["unicode_props"] as! [String: Any]
        expect(expand(props["space_mismatch"]).isEmpty, "Python's re \\s differs from str.isspace")
        let predicates: [(String, (Unicode.Scalar) -> Bool)] = [
            ("word", Py.isWord), ("decimal", Py.isDecimal), ("space", Py.isSpace), ("alpha", Py.isAlpha),
            ("digit", Py.isDigit), ("upper", Py.isUpper),
        ]
        for (name, f) in predicates {
            let python = expand(props[name])
            let diff = assigned.filter { f(Unicode.Scalar($0)!) != python.contains($0) }
            expect(diff.isEmpty, "\(name) differs for \(diff.count) code points: \(diff.prefix(10).map { String(format: "U+%04X", $0) })")
        }
        // Unicode 16 gave these four lowercase letters uppercase forms; Python before 3.14
        // (Unicode 15) leaves them unchanged. Only str.upper() is affected.
        let newer: Set<UInt32> = [0x19B, 0x264, 0xA7D3, 0xA7D5]
        let maps = cases["unicode_maps"] as! [String: [String: [Int]]]
        let mappings: [(String, (Scalars) -> Scalars)] = [("lower", Py.lower), ("upper", Py.upper), ("casefold", Py.casefold)]
        for (name, f) in mappings {
            let table = maps[name]!
            var diff: [UInt32] = []
            for c in assigned {
                let want = (table[String(c)] ?? [Int(c)]).map { UInt32($0) }
                if f([Unicode.Scalar(c)!]).map(\.value) != want && !(name == "upper" && newer.contains(c)) { diff.append(c) }
            }
            expect(diff.isEmpty, "\(name) differs for \(diff.count) code points: \(diff.prefix(10).map { String(format: "U+%04X", $0) })")
        }
        for c in cases["lower_strings"] as! [[String]] {
            equal(String(Py.lower(c[0].scalars)).scalars, c[1].scalars, "lower \(c[0])")
        }
    }
}

// The speech stack (formerly Operator Dev only, in both products since 2026-10-03): language
// routing, the Dictionary term fix, live transcription, edits and Dictionary decisions.
extension Checks {
    /// Language routing (Text/SpeechRoute.swift): only the selected speech model and
    /// Whisper's detection decide.
    static func autoRouteTests() {
        let whisper = SpeechRouting.whisper, cohere = SpeechRouting.cohere
        // A fixed language: the speech model in it, when it knows it.
        let english = SpeechRouting.fixed("en", model: cohere)!
        equal(english.language, "en")
        equal(english.source, "fixed")
        equal(english.detector, nil)
        equal(english.attempts.count, 0)
        equal(english.json["detector"] as? String, nil)
        equal(SpeechRouting.fixed("nl", model: cohere)?.language, "nl")
        equal(SpeechRouting.fixed("nl", model: cohere)?.model, cohere)
        equal(SpeechRouting.fixed("pt-BR", model: cohere)?.language, "pt")
        equal(SpeechRouting.fixed("sv", model: cohere)?.language, nil)
        equal(SpeechRouting.fixed("sv", model: whisper)?.language, "sv")
        equal(SpeechRouting.fixed("sv", model: whisper)?.source, "fixed")
        equal(SpeechRouting.fixed("auto", model: whisper)?.language, nil)
        equal(SpeechRouting.languages(cohere).count, 14)
        equal(SpeechRouting.languages(whisper), WhisperLanguages.all)
        // Restriction to the speech model's languages, renormalized; the raw top is kept.
        let cohereSet = SpeechRouting.languages(cohere)
        let swedishish = SpeechRouting.attempt([("sv", 0.6), ("nl", 0.3), ("de", 0.1)], allowed: cohereSet, source: "live",
                                               speechSeconds: 1.2, audioSeconds: 2, detectSeconds: 0.01, detector: LanguageDetection.whisper)
        equal(swedishish.language, "nl"); equal(swedishish.second, "de"); equal(swedishish.raw, "sv")
        expect(abs(swedishish.probability - 0.75) < 1e-9, "renormalized \(swedishish.probability)")
        equal(swedishish.rawProbability, 0.6)
        expect(abs(swedishish.mass - 0.4) < 1e-9, "mass \(swedishish.mass)")
        expect(abs((swedishish.json["mass"] as? Double ?? 0) - 0.4) < 1e-9, "mass in json")
        equal(swedishish.sure, false)
        equal(swedishish.json["raw"] as? String, "sv")
        equal(swedishish.json["detector"] as? String, LanguageDetection.whisper)
        let whisperSet = SpeechRouting.languages(whisper)
        equal(SpeechRouting.attempt([("sco", 0.7), ("en", 0.3)], allowed: whisperSet, source: "stop").language, "en")
        equal(SpeechRouting.attempt([], allowed: whisperSet, source: "stop").language, nil)
        equal(SpeechRouting.restrict([("xx", 1)], to: cohereSet).count, 0)
        // Decisions: a sure try decides live; unsure waits; in doubt at the stop the previous
        // dictation's language wins, else English: never the unsure guess.
        let unsure = SpeechRouting.attempt([("nl", 0.76), ("en", 0.2)], allowed: cohereSet, source: "live", speechSeconds: 1.6, audioSeconds: 2.4)
        equal(SpeechRouting.decide([unsure], model: cohere, final: false)?.language, nil)
        let atStop = SpeechRouting.attempt([("nl", 0.55), ("en", 0.45)], allowed: cohereSet, source: "stop", speechSeconds: 2.0)
        let stopRoute = SpeechRouting.decide([unsure, atStop], model: cohere, final: true)
        equal(stopRoute?.language, "en"); equal(stopRoute?.model, cohere); equal(stopRoute?.source, "default")
        equal(stopRoute?.detected, "nl"); equal(stopRoute?.attempts.count, 2)
        let inDoubt = SpeechRouting.decide([unsure, atStop], model: cohere, final: true, previous: "de")
        equal(inDoubt?.language, "de"); equal(inDoubt?.source, "previous"); equal(inDoubt?.detected, "nl")
        // A previous language the speech model lacks counts as none; no detection at all is doubt too.
        equal(SpeechRouting.decide([atStop], model: cohere, final: true, previous: "sv")?.language, "en")
        equal(SpeechRouting.decide([atStop], model: cohere, final: true, previous: "sv")?.source, "default")
        equal(SpeechRouting.decide([], model: cohere, final: true, previous: "nl")?.language, "nl")
        equal(SpeechRouting.decide([], model: cohere, final: true)?.source, "default")
        // At the stop a clear lead is enough (p ≥ 0.6 with enough mass): the maintainer's short switches to
        // German (0.645) and Dutch (0.833) used to fall back to the previous language.
        let germanStop = SpeechRouting.attempt([("de", 0.609), ("en", 0.3), ("nl", 0.035)], allowed: cohereSet, source: "stop", speechSeconds: 1.18)
        equal(SpeechRouting.decide([germanStop], model: cohere, final: true, previous: "en")?.language, "de")
        equal(SpeechRouting.decide([germanStop], model: cohere, final: true, previous: "en")?.source, "stop")
        let dutchStop = SpeechRouting.attempt([("nl", 0.828), ("en", 0.15), ("de", 0.016)], allowed: cohereSet, source: "stop", speechSeconds: 1.98)
        equal(SpeechRouting.decide([dutchStop], model: cohere, final: true, previous: "de")?.language, "nl")
        // While talking 0.83 still waits.
        equal(SpeechRouting.decide([dutchStop], model: cohere, final: false)?.language, nil)
        // A sure stop detection decides; so does an earlier sure try.
        let sureStop = SpeechRouting.attempt([("nl", 0.97), ("en", 0.02)], allowed: cohereSet, source: "stop", speechSeconds: 2.5)
        equal(SpeechRouting.decide([unsure, sureStop], model: cohere, final: true, previous: "en")?.language, "nl")
        equal(SpeechRouting.decide([unsure, sureStop], model: cohere, final: true, previous: "en")?.source, "stop")
        let sure = SpeechRouting.attempt([("nl", 0.95), ("en", 0.04)], allowed: cohereSet, source: "live", speechSeconds: 3.1,
                                         audioSeconds: 4.2, detectSeconds: 0.3, detector: LanguageDetection.whisper)
        let live = SpeechRouting.decide([unsure, sure], model: cohere, final: false)
        equal(live?.language, "nl"); equal(live?.detector, LanguageDetection.whisper); equal(live?.detected, "nl"); equal(live?.source, "live")
        let json = live!.json
        equal(json["model"] as? String, cohere); equal(json["detector"] as? String, LanguageDetection.whisper); equal(json["raw"] as? String, "nl")
        equal((json["attempts"] as? [[String: Any]])?.count, 2)
        equal(json["mass"] as? Double, 0.99)
        expect(json["pick"] == nil && json["mode"] == nil, "no pick or Automatic fields")
        // Whisper transcribes in the detected language, never "auto".
        let swedish = SpeechRouting.attempt([("sv", 0.99)], allowed: whisperSet, source: "stop")
        equal(SpeechRouting.decide([swedish], model: whisper, final: true)?.language, "sv")
        equal(SpeechRouting.decide([], model: whisper, final: false)?.language, nil)
        // Stricter: a high renormalized probability over little raw mass is not sure; at the stop
        // with under minimumMass, the previous dictation's language wins (if the model knows it).
        let catchAll = SpeechRouting.attempt([("br", 0.9), ("es", 0.03), ("pt", 0.002)], allowed: cohereSet, source: "live",
                                             speechSeconds: 1.2, detector: LanguageDetection.whisper)
        expect(catchAll.probability > 0.9 && !catchAll.sure, "little mass is never sure")
        equal(SpeechRouting.decide([catchAll], model: cohere, final: false)?.language, nil)
        let previous = SpeechRouting.decide([catchAll], model: cohere, final: true, previous: "nl")
        equal(previous?.language, "nl"); equal(previous?.source, "previous"); equal(previous?.detected, "es")
        equal(SpeechRouting.decide([catchAll], model: cohere, final: true, previous: "sv")?.language, "en")
        equal(SpeechRouting.decide([catchAll], model: cohere, final: true)?.language, "en")
        // The live schedule.
        equal(SpeechRouting.due(speech: 0.9, tried: nil), false)
        equal(SpeechRouting.due(speech: 1.0, tried: nil), true)
        equal(SpeechRouting.due(speech: 1.4, tried: 1.1), false)
        equal(SpeechRouting.due(speech: 1.6, tried: 1.1), true)
        equal(SpeechRouting.due(speech: 9, tried: 8.4), true)
        equal(SpeechRouting.due(speech: 40, tried: 30.2), false)
        // Also due on recording time while the new audio has speech (the measure undercounts real voices).
        equal(SpeechRouting.due(speech: 1.2, tried: 1.18, audio: 2.4, triedAudio: 1.9, recentSpeech: 0.3), true)
        equal(SpeechRouting.due(speech: 1.2, tried: 1.18, audio: 2.3, triedAudio: 1.9, recentSpeech: 0.3), false)
        equal(SpeechRouting.due(speech: 1.2, tried: 1.18, audio: 2.4, triedAudio: 1.9, recentSpeech: 0.05), false)
        equal(SpeechRouting.due(speech: 1.2, tried: 1.18, audio: 31, triedAudio: 30.2, recentSpeech: 1), false)
        do {
            // Speech after a point, against the whole recording's floor: quiet first second, then a tone.
            let quiet = [Float](repeating: 0.0005, count: 16000)
            let tone = (0..<16000).map { Float(sin(Double($0) * 0.2) * 0.3) }
            let audio = quiet + tone + tone
            expect(SpeechActivity.speechSeconds(audio, after: 32000) > 0.9, "speech after a point counts against the whole floor")
            equal(SpeechActivity.speechSeconds(audio, after: 48000), 0)
        }
        // Whisper's window: 10 s, at the stop 30 s when Whisper transcribes (its encoding is reused).
        equal(SpeechRouting.whisperWindow, 10)
        equal(SpeechRouting.stopWindow(model: whisper), 30)
        equal(SpeechRouting.stopWindow(model: cohere), 10)
        // Language detection is always Whisper's.
        equal(LanguageDetection.whisper, "whisper")
        equal(SpeechRouting.attempt([("nl", 1)], allowed: cohereSet, source: "stop").detector, "whisper")
        // The speech measure: 1 s of silence, then a tone (speech for SpeechActivity).
        var audio = [Float](repeating: 0.0001, count: 16000)
        audio += (0..<48000).map { Float(sin(Double($0) * 0.1) * 0.3) }
        let prefix = SpeechRouting.speechPrefix(audio, seconds: 2)
        expect(prefix != nil && prefix! > 16000 + 30000 && prefix! <= 16000 + 33600, "speech prefix \(String(describing: prefix))")
        equal(SpeechRouting.speechPrefix(Array(audio[..<20000]), seconds: 2), nil)
    }

    static func termFixTests(_ vocabulary: Vocabulary) {
        let dictionary = ["Qwen", "Tauri", "Forksmith", "Statamic", "Horizon", "Laravel", "PM2", "Rooms", "Orbit", "DLF", "metallib", "Init"]
        // The matches as replacements (the app only proposes them; Qwen decides: decisionTests).
        func fix(_ text: String, _ words: [String] = dictionary) -> String {
            var out = text
            for m in TermFix.matches(text, dictionary: words, isCommon: { vocabulary.isCommonWord($0, language: "en") },
                                     isVeryCommon: { vocabulary.isVeryCommonWord($0, language: "en") }).reversed() {
                out.replaceSubrange(m.range, with: m.replacement)
            }
            return out
        }
        // Wanted: sound-alikes, split words, case, a possessive.
        equal(fix("check if quen runs on towery and ping fork smith"), "check if Qwen runs on Tauri and ping Forksmith")
        equal(fix("First, we fix the Larival tests."), "First, we fix the Laravel tests.")
        equal(fix("Larival's tests"), "Laravel's tests")
        equal(fix("If it is the Metallid, cache it."), "If it is the metallib, cache it.")
        equal(fix("open the dlf project in statamic"), "open the DLF project in Statamic")
        // Short terms with a digit: a sound-alike first letter (Cohere wrote "D3 code" for T3).
        equal(fix("Here in D3 code, the toolbar is gone.", ["T3"]), "Here in T3 code, the toolbar is gone.")
        equal(fix("restart it with BM2", dictionary), "restart it with PM2")
        equal(fix("D3 and T3 and D4 and B3 and D33", ["T3"]), "T3 and T3 and D4 and B3 and D33")
        equal(fix("We use D3 for charts.", ["Qwen"]), "We use D3 for charts.")
        equal(fix("D3 and T3", ["T3", "D3"]), "D3 and T3", "another Dictionary word stays")
        // Unwanted: common words (case only too), another term's word, short joins, punctuation
        // between words, digits, a name that is a common word.
        equal(fix("two rooms in orbit around the moon"), "two rooms in orbit around the moon")
        equal(fix("put it in it"), "put it in it")
        equal(fix("from the Statamic API today"), "from the Statamic API today")
        equal(fix("fork, smith"), "fork, smith")
        equal(fix("a true tree tour and terry and dairy"), "a true tree tour and terry and dairy")
        // Names: a capitalized, less common word inside a sentence with the term's sounds and first
        // letter (Cohere's "Quinn", "Tory"); not at a sentence start, not lowercase, not "Ken".
        equal(fix("Can you check if Quinn runs on Tory?"), "Can you check if Qwen runs on Tauri?")
        equal(fix("Quinn is here. Ask Ken and Gwen, and quinn."), "Quinn is here. Ask Ken and Gwen, and quinn.")
        equal(fix("We went to the Tower and the Tree."), "We went to the Tower and the Tree.")
        equal(fix("pm 2 and PM3"), "pm 2 and PM3")
        equal(fix("RMS and DRI levels, the operator-dev build", dictionary + ["Operator"]), "RMS and DRI levels, the operator-dev build")
        equal(fix("nothing here", []), "nothing here")
        let changes = TermFix.matches("quen and fork smith", dictionary: dictionary) { vocabulary.isCommonWord($0, language: "en") }.map(\.change)
        equal(changes, [TermFix.Change(heard: "quen", term: "Qwen"), TermFix.Change(heard: "fork smith", term: "Forksmith")])
        // Skeletons and similarity.
        equal(String(TermFix.skeleton(Array("qwen"))), String(TermFix.skeleton(Array("quen"))))
        equal(String(TermFix.skeleton(Array("tauri"))), "tr")
        expect(TermFix.similarity(Array("towery"), Array("tauri")) >= 0.6, "towery ~ tauri")
    }

    /// No time limit: a slow reply after the stop is still used;
    /// the former sentence parts (Pause.minSentencePart, OPERATOR_LIVE_WINDOW=off) keep their guard.
    static func stopBudgetTests(_ rules: CleanupRules) throws {
        equal(PostProcessor.stopTimeout, .infinity, "no stop limit")
        equal(PostProcessor.timeout, .infinity, "no limit during the recording")
        let rate = Pause.rate
        equal(Pause.boundary(offset: 0, cut: 3 * rate, end: 3 * rate + 3200), nil, "a 3.2 s pause part is too short")
        equal(Pause.boundary(offset: 0, cut: 3 * rate, end: 3 * rate + 3200, minimum: Pause.minSentencePart), 3 * rate)
        let model = FakeModel()
        model.replies = ["the tail": "The tail."]
        let atStop = PostProcessor(model: model, rules: rules, terms: [], timeout: PostProcessor.stopTimeout, clock: { model.now })
        model.delay = 3
        let slow = atStop.run("the tail", language: "en")
        equal(slow.status, .cleaned); equal(slow.text, "The tail.")
        expect(slow.seconds >= 3, "its time is recorded")
        equal(PostProcessor.status(of: [slow]), .cleaned)
        equal(PostProcessor.status(of: []), .skipped)
    }

    /// Live transcription in a window (Text/SentenceWindow.swift): sentence splitting and joining,
    /// alignment after committed text, commits of stable sentences only (never the growing last
    /// one), hard cuts at Silero's pauses, the context (cleaned sentences since the last hard cut),
    /// and the stop's short limit for the new sentences.
    static func sentenceWindowTests(_ rules: CleanupRules) throws {
        // Splitting and joining.
        equal(Sentences.split("Check the queue. Then restart it! Why? 3 jobs failed."),
              ["Check the queue.", "Then restart it!", "Why?", "3 jobs failed."])
        equal(Sentences.split("Use e.g. the old one, version 3.5. \"Done,\" he said."), ["Use e.g. the old one, version 3.5.", "\"Done,\" he said."])
        equal(Sentences.split("It ends here"), ["It ends here"])
        equal(Sentences.split("  "), [])
        equal(Sentences.split("你好。我们走吧！好"), ["你好。", "我们走吧！", "好"])
        equal(Sentences.join(["One.", "Two."]), "One. Two.")
        equal(Sentences.join(["你好。", "我们走吧！"]), "你好。我们走吧！")
        equal(Sentences.ends("Done.\""), true); equal(Sentences.ends("not yet,"), false)
        // The stop keeps the newest pass's finished sentences (heard with more context) when its
        // own text ends a sentence after the same words; a sentence that went on is not kept.
        equal(Sentences.keep(["Orbit moet voor elke branch een instantie maken."], in: ["Orbit moet voor elke Brents een instantie maken, zet de code.", "Klaar."]), nil)
        equal(Sentences.keep(["Orbit moet voor elke branch een instantie maken."], in: ["Orbit moet voor elke Brents een instantie maken.", "Zet de code."]),
              ["Orbit moet voor elke branch een instantie maken.", "Zet de code."])
        equal(Sentences.keep(["I want to change the page."], in: ["I want to change the page so it fits."]), nil)
        equal(Sentences.keep(["Not finished"], in: ["Not finished.", "Next."]), nil)
        // Words said after the newest pass that Cohere joined to its last sentence are new: within
        // the one-in-eight tolerance they were dropped.
        let restarted = "I restarted the worker this morning, but the jobs keep failing with a timeout."
        equal(Sentences.keep(["Can you check why the queue is stuck?", restarted],
                             in: ["Can you check why the queue is stuck?", "I restarted the worker this morning, but the jobs keep failing with a timeout before lunch."]), nil)
        equal(Sentences.keep(["Can you check why the queue is stuck?", restarted],
                             in: ["Can you check why the queue is stuck?", "I restarted the worker this morning but the jobs keep failing with the timeout.", "Before lunch."]),
              ["Can you check why the queue is stuck?", restarted, "Before lunch."])
        // Alignment: the words after the committed ones, also when a comma or word changed.
        equal(Sentences.remainder(of: "Move the calls. Then mock them.", after: "Move the calls.").text, "Then mock them.")
        equal(Sentences.remainder(of: "Move the calls, then mock them.", after: "Move the calls.").text, "Then mock them.")
        equal(Sentences.remainder(of: "Move all the calls. Then mock them.", after: "Move the calls.").text, "Then mock them.")
        equal(Sentences.remainder(of: "Move the calls.", after: "Move the calls.").text, "")
        equal(Sentences.remainder(of: "Hello there.", after: "").text, "Hello there.")
        expect(!Sentences.aligned(Sentences.remainder(of: "Something else entirely now", after: "Move the calls into one class").distance,
                                  committed: "Move the calls into one class"), "a different text is not trusted")

        // The window: Cohere's text for each audio length, as a stand-in.
        let rate = SentenceWindow.rate
        var recording = [Int16](repeating: 600, count: rate * 31)
        func read(_ start: Int, _ end: Int?) throws -> [Int16] {
            let stop = min(end ?? recording.count, recording.count)
            return start < stop ? Array(recording[start..<stop]) : []
        }
        var heard: [Int: String] = [:]
        var transcribed: [Int] = []
        func transcribe(_ samples: [Int16]) throws -> String {
            transcribed.append(samples.count)
            return heard[samples.count] ?? ""
        }
        // Speech after a sample: every sample counts (the default measures energy).
        let speech: (Int) -> Double = { Double(max(0, recording.count - $0)) / Double(rate) }
        let model = FakeModel()
        model.replies = ["Then we can mock it.": "Then, we can mock it."]
        let during = PostProcessor(model: model, rules: rules, terms: [], clock: { model.now })
        let atStop = PostProcessor(model: model, rules: rules, terms: [], timeout: PostProcessor.stopTimeout, clock: { model.now })
        var settled: [(raw: String, context: [String], stop: Bool)] = []
        let settle: SentenceWindow.Settle = { raw, context, stop in
            settled.append((raw, context, stop))
            let processor = stop ? atStop : during
            return SentenceWindow.Sentence(raw: raw, text: raw, outcome: processor.run(raw, language: "en", before: context.joined(separator: " ")))
        }
        equal(SentenceWindow.standardRoll, 0, "the window starts again at every known sentence end")
        let window = SentenceWindow()
        window.rollAfter = 20 * rate
        window.locate = false
        let request: [String: Any] = ["requestId": "w", "model": "cohere-transcribe", "language": "en", "dictionary": [Any](), "context": ""]
        func hint(_ seconds: Double, hard: Bool = false, _ request: [String: Any] = request) throws {
            let cut = Int(seconds * Double(rate))
            try window.update(request, cut: cut, end: cut + 3200, hard: hard, read: read, transcribe: transcribe, settle: settle)
        }
        let s1 = "Move the calls into one class.", s2 = "Then we can mock it.", s3 = "Swap providers later.", s4 = "And test it."
        do {
            let memo = SentenceWindow()
            var calls = 0, cleans = 0
            let decode: SentenceWindow.Transcribe = { _ in calls += 1; return s1 }
            let clean: SentenceWindow.Settle = { raw, _, _ in
                cleans += 1
                return SentenceWindow.Sentence(raw: raw, text: raw)
            }
            for _ in 0..<2 {
                try memo.update(request, cut: rate, end: rate, hard: false, read: read, transcribe: decode, settle: clean)
            }
            equal(calls, 1)
            equal(cleans, 1)
            for _ in 0..<2 {
                _ = try memo.recognize(read(0, 8000), from: 0, transcribe: decode)
                _ = try memo.recognize(read(8000, rate), from: 8000, transcribe: decode)
            }
            equal(calls, 3, "left and right boundary probes are memoized independently")
            memo.previousTokens = [[1, 2]]
            _ = try memo.recognize([Int16](repeating: 601, count: rate), from: 0, transcribe: decode)
            equal(calls, 4, "replacement audio of the same length must be decoded")
            equal(memo.previousTokens, [])
            memo.clear()
            _ = try memo.recognize(read(0, rate), from: 0, transcribe: decode)
            equal(calls, 5, "no cross-dictation reuse")
        }
        // Pass 1 at a gap: one sentence, the last one: not committed (cleaned ahead only).
        heard[3 * rate] = s1
        try hint(3)
        equal(window.committed.count, 0, "the last sentence is never committed")
        equal(window.preview, s1, "an open sentence is the live text")
        equal(settled.last?.raw, s1, "an open sentence is cleaned ahead")
        // Pass 2: the next sentence has started: the first is committed, with its cleanup from pass 1.
        heard[6 * rate] = "\(s1) Then we can"
        try hint(6)
        equal(window.committed.map(\.raw), [s1])
        equal(window.committed.first?.outcome?.status, .unchanged)
        equal(window.stats.reused, 1, "no second cleanup for an unchanged sentence")
        equal(window.start, 0, "the window keeps its start")
        equal(transcribed.last, 6 * rate, "each pass hears the whole window")
        // Pass 3: the growing sentence changed ("we can" → "we can mock it."); still the last one.
        heard[9 * rate] = "\(s1) \(s2)"
        try hint(9)
        equal(window.committed.count, 1, "an unstable tail waits")
        // Pass 4: Cohere wrote a comma where pass 3 had a full stop: not stable.
        heard[12 * rate] = "\(s1) Then we can mock it, and swap"
        try hint(12)
        equal(window.committed.count, 1, "a changed sentence is not stable")
        // Pass 5: s2 and s3 are followed by more: committed (s2 cleaned ahead with the same context).
        heard[15 * rate] = "\(s1) \(s2) \(s3) And"
        try hint(15)
        equal(window.committed.map(\.raw), [s1, s2, s3])
        equal(window.committed[1].final, "Then, we can mock it.")
        equal(window.preview, "\(s1) Then, we can mock it. \(s3) And", "live text keeps committed sentences and the open word")
        equal(settled.last?.raw, s3); equal(settled.last?.context, [s1, "Then, we can mock it."])
        expect(settled.allSatisfy { !$0.stop }, "sentences during the recording get the full limit")
        // A Silero pause (at least 1 s): the window starts again at the end of s2 (pass 3 ended
        // there and pass 5 went on from it), so the sentence before the pause is heard with what follows: no seam.
        heard[17 * rate] = "\(s1) \(s2) \(s3) \(s4)"
        try hint(17, hard: true)
        equal(window.committed.map(\.raw), [s1, s2, s3])
        equal(window.start, 9 * rate, "rolled to a known sentence end, not cut at the pause")
        equal(window.inWindow, 1)
        equal(window.stats.rolls, 1); equal(window.stats.cuts, 0)
        // Context: the cleaned sentences since the last real pause; only the new sentence is rewritten.
        equal(settled.last?.raw, s4)
        equal(settled.last?.context, [s1, "Then, we can mock it.", s3], "cleaned context")
        equal(model.calls.last?.before, "\(s1) Then, we can mock it. \(s3)")
        equal(model.calls.last?.text, s4, "only the new sentence is rewritten")
        // The stop: Cohere hears the open window once more; s4 was cleaned ahead with the same
        // context, so only the new last sentence is cleaned after the stop; a slow reply is still used.
        heard[recording.count - 9 * rate] = "\(s3) \(s4) One more thing."
        model.delay = 0.8
        let calls = model.calls.count
        let finished = try window.finish(request, read: read, transcribe: transcribe, settle: settle, speech: speech)
        equal(finished.sentences.map(\.raw), [s1, s2, s3, s4, "One more thing."])
        equal(finished.stop, 4, "only the last sentence is cleaned after the stop")
        equal(model.calls.count, calls + 1)
        equal(settled.last?.stop, true); equal(settled.last?.raw, "One more thing.")
        equal(settled.last?.context, [], "the sentence after the pause reads only what follows it")
        equal(finished.sentences.last?.outcome?.status, .unchanged)
        expect((finished.sentences.last?.outcome?.seconds ?? 0) >= 0.8, "no time limit")
        equal(finished.stats["stopSentences"] as? Int, 2); equal(finished.stats["stopCleaned"] as? Int, 1)
        equal(window.committed.count, 0, "finish clears the window")
        model.delay = 0

        // No speech after the newest pass (it ended in the silence before the stop):
        // the stop uses that pass's text and its cleanup done ahead, without transcribing again.
        recording = [Int16](repeating: 600, count: rate * 8)
        let quiet: [String: Any] = ["requestId": "q", "model": "cohere-transcribe", "language": "en", "dictionary": [Any](), "context": ""]
        heard = [3 * rate: s1, 6 * rate: "\(s1) \(s2)"]
        try hint(3, quiet); try hint(6, quiet)
        transcribed = []
        let calm = try window.finish(quiet, read: read, transcribe: transcribe, settle: settle, speech: { _ in 0.05 })
        equal(calm.sentences.map(\.raw), [s1, s2]); equal(transcribed.count, 0, "no pass at the stop")
        equal(calm.stats["reusedPass"] as? Bool, true); equal(calm.stats["stopCleaned"] as? Int, 0)
        // Speech after it: transcribed again, from the end of s1 (pass 1 ended there, pass 2 went on).
        heard[5 * rate] = "\(s2) \(s3)"
        try hint(3, quiet); try hint(6, quiet)
        transcribed = []
        let more = try window.finish(quiet, read: read, transcribe: transcribe, settle: settle, speech: speech)
        equal(more.sentences.map(\.raw), [s1, s2, s3]); equal(more.stats["reusedPass"] as? Bool, false)
        equal(transcribed, [5 * rate], "the stop hears only the open sentences")
        // Last words right after the newest pass, with no silence before the stop (// the last words went missing). The slice after the pass has its noise floor inside the
        // speech and counted none of it; against the whole recording's floor it is speech, so the
        // stop transcribes it. Audio: (seconds, level) parts, alternating ± level (its RMS).
        func audio(_ parts: [(Double, Int16)]) -> [Int16] {
            parts.flatMap { seconds, level in (0..<Int(seconds * Double(rate))).map { $0 % 2 == 0 ? level : -level } }
        }
        recording = audio([(0.5, 20), (2.4, 3000), (0.3, 20), (3.4, 3000)])
        equal(SpeechActivity.speechSeconds(audio([(0.6, 3000)]).map { Float($0) / 32768 }), 0, "a slice of speech alone counts none")
        heard = [3 * rate: s1, 6 * rate: "\(s1) \(s2)", recording.count - 3 * rate: "\(s2) Last words."]
        try hint(3, quiet); try hint(6, quiet)
        transcribed = []
        let abrupt = try window.finish(quiet, read: read, transcribe: transcribe, settle: settle)
        equal(abrupt.sentences.map(\.raw), [s1, s2, "Last words."]); equal(abrupt.stats["reusedPass"] as? Bool, false)
        equal(transcribed, [recording.count - 3 * rate])
        expect(abs((abrupt.stats["afterPassSpeech"] as? Double ?? 0) - 0.6) < 0.03, "0.6 s of speech after the pass: \(abrupt.stats)")
        // Silence after the pass (the floor's level): its text stands, as before.
        recording = audio([(0.5, 20), (2.4, 3000), (0.3, 20), (2.8, 3000), (0.8, 20)])
        try hint(3, quiet); try hint(6, quiet)
        transcribed = []
        let still = try window.finish(quiet, read: read, transcribe: transcribe, settle: settle)
        equal(still.sentences.map(\.raw), [s1, s2]); equal(still.stats["reusedPass"] as? Bool, true); equal(transcribed, [])

        // A pause inside a phrase: Cohere ended the words before it with a full
        // stop. Without a known sentence end the window stays open, so the stop hears the words
        // after the pause with the ones before it, and the phrase stays one sentence.
        recording = [Int16](repeating: 600, count: rate * 8)
        let phrase: [String: Any] = ["requestId": "p", "model": "cohere-transcribe", "language": "en", "dictionary": [Any](), "context": ""]
        heard = [5 * rate: "I'm tired of your.", 8 * rate: "I'm tired of your bad code."]
        try hint(5, hard: true, phrase)
        equal(window.committed.count, 0); equal(window.start, 0, "no cut at the pause"); equal(window.stats.cuts, 0)
        let across = try window.finish(phrase, read: read, transcribe: transcribe, settle: settle, speech: speech)
        equal(across.sentences.map(\.raw), ["I'm tired of your bad code."])
        equal(transcribed.last, 8 * rate, "the stop hears the whole phrase")

        // With `pauseCuts` (measurements), a pause without a known sentence end is a full cut, as
        // the 30 s limit is. A short tail after it (under 1 s of speech) is never transcribed alone
        // (Cohere writes "Thank you." for a breath): it is transcribed with the window before the cut.
        window.pauseCuts = true
        recording = [Int16](repeating: 600, count: rate * 11 / 2)
        transcribed = []
        heard = [5 * rate: "First part.", rate * 11 / 2: "First part. Look at ending."]
        let other: [String: Any] = ["requestId": "x", "model": "cohere-transcribe", "language": "en", "dictionary": [Any](), "context": ""]
        try hint(5, hard: true, other)
        equal(window.committed.map(\.raw), ["First part."]); equal(window.start, 5 * rate); equal(window.stats.cuts, 1)
        let joined = try window.finish(other, read: read, transcribe: transcribe, settle: settle, speech: speech)
        equal(joined.sentences.map(\.raw), ["First part.", "Look at ending."])
        equal(transcribed.last, rate * 11 / 2, "the tail is transcribed with the window before the cut")
        equal(joined.stats["joinedTail"] as? Bool, true)
        equal(settled.last?.context, [], "after a real pause the context starts again")
        // A silent tail is not transcribed at all.
        transcribed = []
        try hint(5, hard: true, other)
        let silent = try window.finish(other.merging(["speechEnd": 5 * rate - 100]) { $1 }, read: read, transcribe: transcribe, settle: settle)
        equal(silent.sentences.map(\.raw), ["First part."]); equal(transcribed.count, 1)
        equal(silent.stats["silentTail"] as? Bool, true)
        // Silero's speechEnd is only a hint: it scores whole 256 ms chunks and missed the last
        // words before the stop. The energy says speech, so the tail is transcribed (with the
        // window before the cut: under 1 s of speech).
        recording = audio([(0.3, 20), (4.2, 3000), (0.7, 20), (0.5, 3000)])
        heard[recording.count] = "First part. Look at ending."
        transcribed = []
        try hint(5, hard: true, other)
        let missed = try window.finish(other.merging(["speechEnd": 5 * rate - 100]) { $1 }, read: read, transcribe: transcribe, settle: settle)
        equal(missed.sentences.map(\.raw), ["First part.", "Look at ending."])
        equal(missed.stats["silentTail"] as? Bool, false); equal(missed.stats["joinedTail"] as? Bool, true)
        equal(transcribed.last, recording.count)
        // A breath earlier in a long silent tail (Silero heard no speech, nothing at the end): still skipped.
        recording = audio([(0.3, 20), (4.2, 3000), (0.7, 20), (0.3, 3000), (1.5, 20)])
        transcribed = []
        try hint(5, hard: true, other)
        let breath = try window.finish(other.merging(["speechEnd": 5 * rate - 100]) { $1 }, read: read, transcribe: transcribe, settle: settle)
        equal(breath.sentences.map(\.raw), ["First part."]); equal(transcribed.count, 1)
        equal(breath.stats["silentTail"] as? Bool, true)
        window.pauseCuts = false

        // A long window moves its start to a committed sentence end with a known position.
        recording = [Int16](repeating: 600, count: rate * 40)
        let long: [String: Any] = ["requestId": "l", "model": "cohere-transcribe", "language": "en", "dictionary": [Any](), "context": ""]
        let a = "Alpha one.", b = "Beta two.", c = "Gamma three."
        for (second, text) in [(8, a), (16, "\(a) \(b)"), (22, "\(a) \(b) \(c) Delta")] {
            heard[second * rate] = text
            try hint(Double(second), long)
        }
        equal(window.committed.map(\.raw), [a, b, c])
        equal(window.start, 16 * rate, "rolled to the end of the second sentence (pass 2 ended there)")
        equal(window.inWindow, 1, "c stays in the window")
        window.clear()
        // At the stop the window starts at the newest known sentence end, even under `rollAfter`.
        heard = [8 * rate: a, 16 * rate: "\(a) \(b)"]
        try hint(8, long); try hint(16, long)
        equal(window.start, 0, "16 s is not past 20 s")
        heard[16 * rate] = "\(b) \(c)"
        transcribed = []
        let rolled = try window.finish(long.merging(["samples": 24 * rate]) { $1 }, read: { start, _ in Array(recording[start..<(24 * rate)]) },
                                       transcribe: transcribe, settle: settle, speech: speech)
        equal(transcribed, [16 * rate], "the stop hears from the end of the first sentence")
        equal(rolled.sentences.map(\.raw), [a, b, c])

        // Stop latency (2026-10-02): with the standard roll the window starts again at every known
        // sentence end, so the stop hears only the last sentences, however long the dictation.
        recording = [Int16](repeating: 600, count: rate * 12)
        let every = SentenceWindow()
        let r: [String: Any] = ["requestId": "r", "model": "cohere-transcribe", "language": "en", "dictionary": [Any](), "context": ""]
        func gap(_ seconds: Double, _ text: String, from: Double) throws {
            heard[Int((seconds - from) * Double(rate))] = text
            let cut = Int(seconds * Double(rate))
            try every.update(r, cut: cut, end: cut + 3200, hard: false, read: read, transcribe: transcribe, settle: settle)
        }
        transcribed = []
        try gap(3, s1, from: 0)
        equal(every.start, 0, "one pass: no confirmed sentence end yet")
        try gap(6, "\(s1) \(s2)", from: 0)
        equal(every.committed.map(\.raw), [s1])
        equal(every.start, 3 * rate, "pass 2 went on after pass 1's end: the window starts there at once")
        equal(every.inWindow, 0)
        // The next pass hears only from there; pass 2 (carried over the roll as "s2") confirms its own end.
        try gap(9, "\(s2) \(s3)", from: 3)
        equal(transcribed.last, 6 * rate, "a pass hears only the window since the newest known end")
        equal(every.committed.map(\.raw), [s1, s2])
        equal(every.start, 6 * rate, "rolled again, to the end of s2")
        equal(every.stats.rolls, 2); equal(every.stats.cuts, 0)
        // The stop: Cohere hears s3 (unconfirmed, with its draft) and the last sentence only.
        heard[6 * rate] = "\(s3) \(s4)"
        let calls0 = model.calls.count
        let last = try every.finish(r, read: read, transcribe: transcribe, settle: settle, speech: speech)
        equal(transcribed.last, 6 * rate, "the stop hears the last two sentences, not the dictation")
        equal(last.sentences.map(\.raw), [s1, s2, s3, s4])
        equal(last.stats["stopCleaned"] as? Int, 1, "s3 was cleaned ahead"); equal(model.calls.count, calls0 + 1)
        // A gap inside a sentence: Cohere ended "Move the calls." at the audio's end, but the next
        // pass went on within it. That position is never confirmed, so no window starts there.
        let inside = SentenceWindow()
        let i: [String: Any] = ["requestId": "i", "model": "cohere-transcribe", "language": "en", "dictionary": [Any](), "context": ""]
        for (second, text) in [(3, "Move the calls."), (6, s1), (9, "\(s1) \(s2)")] {
            heard[second * rate] = text
            try inside.update(i, cut: second * rate, end: second * rate + 3200, hard: false, read: read, transcribe: transcribe, settle: settle)
            if second == 6 { equal(inside.start, 0, "a gap inside a sentence is never a window start") }
        }
        equal(inside.committed.map(\.raw), [s1])
        equal(inside.start, 6 * rate, "the end of s1 is: pass 2 ended there and pass 3 went on")

        // No gap hint between sentences: a pass commits s1 and s2 without a known end. The end is
        // looked for in the audio (the quietest 100 ms near where the letters put it) and confirmed
        // by Cohere on both sides; then the window starts there.
        recording = [Int16](repeating: 600, count: rate * 8)
        for n in (6 * rate)..<(rate * 62 / 10) { recording[n] = 0 }
        var right = "Then"
        var asked: [Int] = []
        func hear(_ samples: [Int16]) throws -> String {
            asked.append(samples.count)
            if samples.count == 7 * rate { return "\(s1) \(s2) Then" }
            if (6 * rate...(rate * 62 / 10)).contains(samples.count) { return "\(s1) \(s2)" }
            if (rate * 8 / 10...rate).contains(samples.count) { return right }
            if (rate * 18 / 10...2 * rate).contains(samples.count) { return "Then it works." }
            return ""
        }
        let l: [String: Any] = ["requestId": "loc", "model": "cohere-transcribe", "language": "en", "dictionary": [Any](), "context": ""]
        let found = SentenceWindow()
        try found.update(l, cut: 7 * rate, end: 7 * rate + 3200, hard: false, read: read, transcribe: hear, settle: settle)
        equal(found.committed.map(\.raw), [s1, s2])
        expect((6 * rate...(rate * 62 / 10)).contains(found.start), "the window starts in the silence after s2: \(found.start)")
        equal(found.inWindow, 0); equal(found.stats.located, 1)
        asked = []
        let short = try found.finish(l, read: read, transcribe: hear, settle: settle, speech: speech)
        equal(short.sentences.map(\.raw), [s1, s2, "Then it works."])
        expect(asked.count == 1 && asked[0] <= 2 * rate, "the stop hears only the last sentence")
        // Optional boundary checks may stop; they must never advance the audio window
        // or lose the open words needed by finalization.
        for stage in ["left", "right", "throw"] {
            let stoppedWindow = SentenceWindow()
            var stopped = false
            var boundaryCalls = 0
            let stopHear: SentenceWindow.Transcribe = { samples in
                let value = try hear(samples)
                if samples.count < 7 * rate {
                    boundaryCalls += 1
                    if (stage == "left" && boundaryCalls == 1) || (stage == "right" && boundaryCalls == 2) {
                        stopped = true
                    }
                    if stage == "throw" {
                        stopped = true
                        throw SentenceWindow.BoundaryStopped()
                    }
                }
                return value
            }
            try stoppedWindow.update(l, cut: 7 * rate, end: 7 * rate + 3200, hard: false,
                                     read: read, transcribe: stopHear, settle: settle, interrupted: { stopped })
            equal(stoppedWindow.start, 0, "cancelled boundary does not roll: \(stage)")
            equal(stoppedWindow.stats.located, 0, "cancelled boundary is not confirmed: \(stage)")
            equal(boundaryCalls, stage == "right" ? 2 : 1, "no unnecessary next check: \(stage)")
            equal(stoppedWindow.committed.map(\.raw), [s1, s2], "committed text survives: \(stage)")
            let final = try stoppedWindow.finish(l, read: read, transcribe: { _ in "\(s1) \(s2) Then it works." }, settle: settle, speech: speech)
            equal(final.sentences.map(\.raw), [s1, s2, "Then it works."], "finalization retains the open words: \(stage)")
        }
        // The audio after the point heard differently (a word cut): no window start there.
        right = "And then"
        let kept = SentenceWindow()
        try kept.update(l, cut: 7 * rate, end: 7 * rate + 3200, hard: false, read: read, transcribe: hear, settle: settle)
        equal(kept.start, 0); equal(kept.stats.unconfirmed, 1); equal(kept.committed.count, 2)
        equal(SentenceWindow.quietest([Int16](repeating: 500, count: 3200) + [Int16](repeating: 0, count: 1600) + [Int16](repeating: 500, count: 3200)),
              3200 + 800)

        // Self passes (no gap hint for a while): due after `standardSpeech` seconds of speech since
        // the newest pass, checked once per step; speech is measured only when the audio is long enough.
        let need = SelfPass.standardSpeech
        func work(_ seconds: Double, prepared: Bool = false) -> SelfPass.Work? {
            SelfPass.work(count: 6 * rate, end: 0, checked: 0, speech: need, prepared: prepared, heard: { seconds })
        }
        equal(work(1.9), nil)
        equal(work(2), .draft)
        equal(work(2, prepared: true), nil)
        equal(work(4), .pass)
        equal(work(4, prepared: true), .pass)
        var measured = 0
        func heardSpeech(_ seconds: Double) -> () -> Double { { measured += 1; return seconds } }
        let at = 20 * rate, lastEnd = 15 * rate
        expect(SelfPass.due(count: at, end: lastEnd, checked: at - SelfPass.step, speech: need, heard: heardSpeech(need)), "due after 5 s with 4 s of speech")
        expect(!SelfPass.due(count: at, end: lastEnd, checked: at - SelfPass.step + 1, speech: need, heard: heardSpeech(need)), "at most once per step")
        expect(!SelfPass.due(count: at, end: at - 3 * rate, checked: 0, speech: need, heard: heardSpeech(need)), "3 s after the newest pass: not yet")
        equal(measured, 1, "speech is measured only when the audio could hold enough")
        expect(!SelfPass.due(count: at, end: lastEnd, checked: 0, speech: need, heard: heardSpeech(1.5)), "mostly silence: no pass")
        // The cut: the quietest 100 ms of the newest second (a word is rarely split).
        let tail = [Int16](repeating: 500, count: 8000) + [Int16](repeating: 0, count: 1600) + [Int16](repeating: 500, count: 6400)
        equal(SelfPass.cut(tail, count: at), at - SelfPass.look + 8000 + 800)
        // A self pass is a sentence hint: it commits s1 and s2, and their end is located and
        // confirmed by Cohere on both sides before the window starts there.
        right = "Then"
        let own = SentenceWindow()
        try own.update(l, cut: 7 * rate, end: 7 * rate, hard: false, read: read, transcribe: hear, settle: settle, own: true)
        equal(own.committed.map(\.raw), [s1, s2]); equal(own.stats.selfPasses, 1)
        expect((6 * rate...(rate * 62 / 10)).contains(own.start), "the window starts at the located end: \(own.start)")
        equal(own.passEnd, 7 * rate, "the next self pass counts speech from the pass's end")
        // Self passes ending inside a sentence never become a window start; only a pass that a
        // later one went on after does (as with hints).
        recording = [Int16](repeating: 600, count: rate * 12)
        let mid = SentenceWindow()
        mid.locate = false
        for (second, text) in [(3, "Move the calls."), (6, s1), (9, "\(s1) \(s2)")] {
            heard[second * rate] = text
            try mid.update(i, cut: second * rate, end: second * rate, hard: false, read: read, transcribe: transcribe, settle: settle, own: true)
            if second == 6 { equal(mid.start, 0, "a self pass inside a sentence is never a window start") }
        }
        equal(mid.start, 6 * rate); equal(mid.stats.selfPasses, 3)
        let summary = try mid.finish(i, read: read, transcribe: transcribe, settle: settle, speech: speech).stats
        equal(summary["selfPasses"] as? Int, 3)

        // Tail preparation (TailPrep): due after `silence` that follows 0.1 s of new speech, once
        // per silence.
        let loud = [Double](repeating: 0.02, count: 50), hush = [Double](repeating: 0.0005, count: 13)
        func tailDue(_ levels: [Double], prepared: Int = 0) -> Int? {
            TailPrep.due(levels: levels, threshold: 0.003, prepared: prepared, silence: 0.25)
        }
        equal(tailDue(loud + hush), 50, "the silence began after the speech")
        equal(tailDue(loud + Array(hush.dropLast())), nil, "not silent long enough")
        equal(tailDue(loud + hush + hush, prepared: 63), nil, "one tail pass per silence")
        equal(tailDue(loud + hush + [0.02, 0.02, 0.02] + hush, prepared: 63), nil, "a click is no new speech")
        equal(tailDue(loud + Array(hush.dropLast(3)) + [0.02] + [0.0005, 0.0005]), 50, "one stray frame does not end a silence")
        equal(tailDue(loud + Array(hush.dropLast(3)) + [0.02, 0.02, 0.0005]), nil, "two frames do")
        equal(tailDue(loud + Array(hush.dropLast()) + [0.02]), nil, "the newest frame must be silent")
        equal(tailDue(loud + hush + [Double](repeating: 0.02, count: 5) + hush, prepared: 63), 68)
        equal(tailDue([]), nil); equal(tailDue(hush + hush), nil, "no speech yet")
        equal(TailPrep.silence, 0.2); expect(TailPrep.enabled, "tail preparation is on unless OPERATOR_TAIL_PREP=off")
        equal(TailPrep.threshold([0.0001, 0.0001, 0.02]), SpeechActivity.minimumLevel)
        // The speaker went on after a tail pass started: 0.1 s of speech since, a click is not.
        expect(!TailPrep.resumed(levels: loud + hush, threshold: 0.003, prepared: 63), "still silent")
        expect(!TailPrep.resumed(levels: loud + hush + [0.02, 0.02], threshold: 0.003, prepared: 63), "a click")
        expect(TailPrep.resumed(levels: loud + hush + [Double](repeating: 0.02, count: 5), threshold: 0.003, prepared: 63), "speech again")
        expect(!TailPrep.resumed(levels: loud, threshold: 0.003, prepared: 80), "no audio after the pass")

        // A tail pass is disposable: it commits nothing and moves nothing; the stop transcribes the
        // final audio and takes the cleanup call's result the tail pass left for the same words.
        recording = [Int16](repeating: 600, count: rate * 5)
        var cleans: [String] = []
        var cleanStatus = PostOutcome.Status.cleaned
        let mark: SentenceWindow.Settle = { raw, _, _ in
            cleans.append(raw)
            return SentenceWindow.Sentence(raw: raw, text: raw, outcome: PostOutcome(text: "<\(raw)>", status: cleanStatus, reason: "", seconds: 0))
        }
        func tailRequest(_ id: String, context: String = "") -> [String: Any] {
            ["requestId": id, "model": "cohere-transcribe", "language": "en", "dictionary": [Any](), "context": context]
        }
        func tailPass(_ window: SentenceWindow, _ id: String, settings: String = "s", clean: SentenceWindow.Settle? = mark,
                      hear: SentenceWindow.Transcribe? = nil, ended: Bool = false) throws {
            try window.prepareTail(tailRequest(id), cut: 4 * rate, settings: settings, read: read, transcribe: hear ?? transcribe,
                                   settle: clean, heard: speech, interrupted: { ended })
        }
        func tailStop(_ window: SentenceWindow, _ id: String, settings: String? = "s", context: String = "")
            throws -> (sentences: [SentenceWindow.Sentence], stop: Int, stats: [String: Any]) {
            try window.finish(tailRequest(id, context: context), read: read, transcribe: transcribe, settle: mark, speech: { _ in 0 },
                              tailSettings: settings)
        }
        let both = "\(s1) \(s2)"
        heard[4 * rate] = both; heard[5 * rate] = both
        let lossless = SentenceWindow()
        var heardCalls = transcribed.count
        try tailPass(lossless, "a")
        equal(transcribed.count, heardCalls + 1); equal(cleans, [both], "the stop's own cleanup call, made early")
        equal(lossless.committed.count, 0); equal(lossless.start, 0); equal(lossless.passEnd, 0); equal(lossless.stats.passes, 0)
        equal(lossless.preview, "", "a tail pass shows nothing")
        equal(lossless.tail?.fresh, [s1, s2]); equal(lossless.stats.tailPasses, 1); equal(lossless.stats.tailCleaned, 1)
        expect(lossless.belongs(to: "a"), "a dictation without a hint: the window is its own")
        var ended = try tailStop(lossless, "a")
        equal(transcribed.count, heardCalls + 2, "the stop always transcribes the final audio")
        equal(transcribed.last, 5 * rate)
        equal(cleans.count, 1, "the same words: no cleanup call at the stop")
        equal(ended.sentences.map(\.final), ["<\(both)>"]); equal(ended.stop, 1, "cleaned before the stop")
        var tailStats = ended.stats["tail"] as? [String: Any]
        equal(tailStats?["stopCleanupCalls"] as? Int, 0); equal(tailStats?["match"] as? Bool, true)
        equal(tailStats?["passes"] as? Int, 1); equal(tailStats?["cleaned"] as? Int, 1)
        expect(lossless.tail == nil && !lossless.belongs(to: "a"), "the stop ends the dictation's tail state")
        // Other words at the stop (the speaker went on, or a quiet last word): the stop cleans what it heard.
        heard[5 * rate] = "\(both) \(s3)"
        try tailPass(lossless, "b")
        ended = try tailStop(lossless, "b")
        equal(ended.sentences.map(\.raw), ["\(both) \(s3)"]); equal(cleans.last, "\(both) \(s3)")
        tailStats = ended.stats["tail"] as? [String: Any]
        equal(tailStats?["match"] as? Bool, false); equal(tailStats?["stopCleanupCalls"] as? Int, 1); equal(ended.stop, 0)
        heard[5 * rate] = both
        // Other settings at the stop (a Dictionary word, the cleanup model, the app): the stop cleans
        // again. So does a stop that names no settings, and a tail pass with other settings drops
        // what the one before it left.
        for settings in ["other", nil] as [String?] {
            let changed = SentenceWindow()
            try tailPass(changed, "c")
            let count = cleans.count
            ended = try changed.finish(tailRequest("c"), read: read, transcribe: transcribe, settle: mark, speech: { _ in 0 }, tailSettings: settings)
            equal(cleans.count, count + 1, "other settings: the stop's own cleanup call")
            equal((ended.stats["tail"] as? [String: Any])?["stopCleanupCalls"] as? Int, 1)
        }
        let replaced = SentenceWindow()
        try tailPass(replaced, "d", settings: "old")
        var cleanedBefore = cleans.count
        try tailPass(replaced, "d", settings: "new")
        equal(cleans.count, cleanedBefore + 1, "new settings: the tail pass cleans again")
        try tailPass(replaced, "d", settings: "new")
        equal(cleans.count, cleanedBefore + 1, "the same audio and settings: nothing is computed again")
        ended = try tailStop(replaced, "d", settings: "old")
        equal(cleans.count, cleanedBefore + 2, "the old settings' result is gone")
        // Another request at the stop (other screen context): everything prepared is dropped, as without tail passes.
        try tailPass(replaced, "e")
        cleanedBefore = cleans.count
        ended = try tailStop(replaced, "e", context: "other")
        equal(cleans.count, cleanedBefore + 1); expect((ended.stats["tail"] as? [String: Any])?["match"] == nil, "no tail pass left")
        // A window that holds another dictation, or this one with another request, is left alone.
        let busy = SentenceWindow()
        heard[3 * rate] = s1
        try busy.update(tailRequest("f"), cut: 3 * rate, end: 3 * rate, hard: false, read: read, transcribe: transcribe, settle: mark)
        heardCalls = transcribed.count
        try tailPass(busy, "other")
        try busy.prepareTail(tailRequest("f", context: "other"), cut: 4 * rate, settings: "s", read: read, transcribe: transcribe,
                             settle: mark, heard: speech, interrupted: { false })
        equal(transcribed.count, heardCalls); expect(busy.tail == nil && busy.belongs(to: "f"), "untouched"); equal(busy.passEnd, 3 * rate)
        // A regular pass after a tail pass behaves as without it: it commits, and it makes its own
        // cleanup calls (only the stop takes a tail pass's result).
        let plain = SentenceWindow(), tailed = SentenceWindow()
        heard[rate * 9 / 2] = both
        try tailPass(tailed, "g")
        for window in [plain, tailed] {
            cleanedBefore = cleans.count
            try window.update(tailRequest("g"), cut: rate * 9 / 2, end: rate * 9 / 2, hard: false, read: read, transcribe: transcribe, settle: mark)
            equal(Array(cleans[cleanedBefore...]), [s1, s2], "the pass's own cleanup calls")
            equal(window.committed.map(\.raw), [s1])
        }
        equal(tailed.preview, plain.preview); equal(tailed.start, plain.start); equal(tailed.passEnd, plain.passEnd)
        let plainEnd = try tailStop(plain, "g", settings: nil), tailedEnd = try tailStop(tailed, "g")
        equal(tailedEnd.sentences.map(\.final), plainEnd.sentences.map(\.final)); equal(tailedEnd.stop, plainEnd.stop)
        equal(tailedEnd.stats["reusedPass"] as? Bool, true); equal(plainEnd.stats["reusedPass"] as? Bool, true)
        // A tail pass that heard one finished sentence adds no draft: the stop still cleans that
        // sentence with the one after it in one call, as without the tail pass.
        let apart = SentenceWindow()
        heard[4 * rate] = s1
        try tailPass(apart, "h")
        equal(cleans.last, s1)
        ended = try apart.finish(tailRequest("h"), read: read, transcribe: transcribe, settle: mark, speech: speech, tailSettings: "s")
        equal(cleans.last, both, "one call for both sentences"); equal(ended.sentences.map(\.final), ["<\(both)>"])
        heard[4 * rate] = both
        // Ended early: a Cohere call the stop ended leaves no tail pass; a cleanup call that was
        // ended or failed leaves no cleaned text; without `settle` (edits) only Cohere runs.
        let stopped = SentenceWindow()
        try tailPass(stopped, "i", hear: { _ in throw SentenceWindow.BoundaryStopped() }, ended: true)
        expect(stopped.tail == nil, "no tail pass"); equal(stopped.stats.tailStopped, 1)
        cleanedBefore = cleans.count
        try tailPass(stopped, "i", ended: true)
        equal(cleans.count, cleanedBefore, "no cleanup call once the stop arrived"); equal(stopped.tail?.fresh, [s1, s2])
        try tailPass(stopped, "i", clean: nil)
        equal(cleans.count, cleanedBefore, "no cleanup call without settle")
        for status in [PostOutcome.Status.timeout, .skipped] {
            cleanStatus = status
            try tailPass(stopped, "i")
        }
        cleanStatus = .cleaned
        cleanedBefore = cleans.count
        ended = try tailStop(stopped, "i")
        equal(cleans.count, cleanedBefore + 1, "the stop cleans what the ended calls left open")
        equal((ended.stats["tail"] as? [String: Any])?["stopCleanupCalls"] as? Int, 1); equal(ended.stop, 0)
        equal(ended.sentences.map(\.final), ["<\(both)>"])
        // A hint's cleanup ahead and a tail pass's result for the same sentence: the stop takes the
        // draft first, exactly as without the tail pass.
        let drafted = SentenceWindow()
        heard[3 * rate] = s1; heard[4 * rate] = s1; heard[5 * rate] = s1
        try drafted.update(tailRequest("j"), cut: 3 * rate, end: 3 * rate, hard: false, read: read, transcribe: transcribe, settle: mark)
        recording = [Int16](repeating: 600, count: rate * 3) + [Int16](repeating: 601, count: rate * 2)
        cleanedBefore = cleans.count
        try drafted.prepareTail(tailRequest("j"), cut: 4 * rate, settings: "s", read: read, transcribe: transcribe, settle: mark,
                                heard: { _ in 1 }, interrupted: { false })
        equal(cleans.count, cleanedBefore, "already cleaned ahead: the tail pass has nothing to clean")
        ended = try drafted.finish(tailRequest("j"), read: read, transcribe: transcribe, settle: mark, speech: { _ in 1 }, tailSettings: "s")
        equal(cleans.count, cleanedBefore); equal(ended.sentences.map(\.final), ["<\(s1)>"])
        equal((ended.stats["tail"] as? [String: Any])?["match"] as? Bool, true)

        // The recording was released (a cancel): a tail pass never waits for audio, and leaves nothing.
        let released = SentenceWindow()
        try released.prepareTail(tailRequest("k"), cut: 4 * rate, settings: "s", read: { _, _ in throw SentenceWindow.BoundaryStopped() },
                                 transcribe: transcribe, settle: mark, heard: { _ in 1 }, interrupted: { false })
        expect(released.tail == nil, "no tail pass without audio"); equal(released.stats.tailStopped, 1)
        let store = SessionAudio()
        store.receive(kind: 1, id: "k", offset: 0, samples: [Int16](repeating: 1, count: 1000))
        equal(store.available("k", from: 100, to: 1000)?.count, 900)
        let askedAt = Date()
        expect(store.available("k", from: 0, to: 1001) == nil, "not all there: nil, not a part")
        expect(store.available("gone", from: 0, to: 10) == nil && store.available("k", from: 5, to: 4) == nil, "unknown or empty")
        store.receive(kind: 2, id: "k", offset: 0, samples: [])
        expect(store.available("k", from: 0, to: 10) == nil, "released")
        expect(Date().timeIntervalSince(askedAt) < 0.5, "never waits")
        // Whether a tail pass may use the window is known before anything is built for it.
        expect(SentenceWindow().accepts(tail: tailRequest("l")), "a free window")
        expect(busy.accepts(tail: tailRequest("f")) && !busy.accepts(tail: tailRequest("other")), "its own dictation only")
        expect(!busy.accepts(tail: tailRequest("f", context: "other")), "and only with the same request")
        expect(!SentenceWindow().accepts(tail: ["requestId": "l"]), "a request without a model")

        // The requests tail passes prepare for. A pass scheduled with a token runs only while
        // that token is the dictation's: not after a cancel, the stop or a newer request.
        var requests = TailRequests(enabled: true)
        let first = requests.store("a", ["context": "one"])
        expect(first != nil && requests.valid("a", token: first!), "stored")
        let second = requests.store("a", ["context": "two"])
        expect(!requests.valid("a", token: first!) && requests.valid("a", token: second!), "a newer request ends the older token")
        equal(requests.request("a")?.request["context"] as? String, "two")
        let otherToken = requests.store("b", [:])
        requests.end("a")
        expect(!requests.valid("a", token: second!) && requests.request("a") == nil, "cancelled: a pass scheduled before it does not start")
        expect(requests.store("a", ["context": "late"]) == nil && requests.request("a") == nil, "a cancelled dictation takes no request again")
        expect(requests.valid("b", token: otherToken!), "the other recording is untouched")
        expect(!requests.valid("b", token: otherToken! + 1) && !requests.valid("none", token: 1) && requests.store("", [:]) == nil, "unknown")
        for id in ["c", "d", "e", "f"] { requests.store(id, [:], live: ["b", "f"], limit: 4) }
        equal(Set(requests.requests.keys), ["b", "f"], "past the limit only held recordings and the newest stay")
        // Off (OPERATOR_TAIL_PREP=off): nothing is stored, so nothing is ever scheduled.
        var off = TailRequests(enabled: false)
        expect(off.store("a", ["context": "one"]) == nil && off.isEmpty && off.request("a") == nil && !off.valid("a", token: 1), "off keeps nothing")
        off.end("a"); expect(off.isEmpty, "still nothing")

        // The settings digest: everything a cleanup call reads. The stop request the app sends,
        // with a Dictionary word's note and sounds-like variants and the app's window title.
        let stopRequest: [String: Any] = [
            "action": "transcribe", "requestId": "m", "model": "cohere-transcribe", "language": "auto", "samples": 48000, "speechEnd": 40000,
            "context": "Orbit Forksmith", "contextSource": "Screenshot OCR", "pauseTranscription": true, "postProcessing": "gemma4-e4b",
            "cleanupEnabled": true, "termFix": true, "layout": true, "previousLanguage": "en",
            "dictionary": ["Conn", "Mealou"], "appTerms": ["Conn"],
            "dictionaryDetails": ["Conn": ["note": "our agent environment", "soundsLike": ["con", "kahn"]]],
            "app": ["name": "Mail", "id": "com.apple.mail", "category": "public.app-category.productivity", "title": "Re: launch"],
        ]
        func digest(_ request: [String: Any], spoken: String = "en", detected: String? = "en", cleaner: [Int] = [3, 0, 1, Int.max]) -> String {
            TailPrep.settings(request, spoken: spoken, detected: detected, cleaner: cleaner)
        }
        func with(_ key: String, _ value: Any?) -> [String: Any] { var r = stopRequest; r[key] = value; return r }
        let base = digest(stopRequest)
        equal(digest(stopRequest), base, "the same settings: the same digest")
        // The tail pass is the same request under another action, with a cut and no audio counts.
        var asTail = stopRequest
        for (key, value) in ["action": "preparePause", "samples": 0, "cutSample": 32000, "endSeconds": 2.0, "sentenceCut": true, "tailPass": true] as [String: Any] {
            asTail[key] = value
        }
        asTail["speechEnd"] = nil
        equal(digest(asTail), base, "a tail pass and the stop with the same settings agree")
        equal(digest(with("contextSource", "Accessibility")), base, "where the context came from is not read")
        equal(digest(with("previousLanguage", "nl")), base, "the language route is in `spoken`")
        let changed: [(String, [String: Any])] = [
            ("a sounds-like variant", with("dictionaryDetails", ["Conn": ["note": "our agent environment", "soundsLike": ["con"]]])),
            ("a note", with("dictionaryDetails", ["Conn": ["note": "the app", "soundsLike": ["con", "kahn"]]])),
            ("no details", with("dictionaryDetails", nil)),
            ("the window title", with("app", ["name": "Mail", "id": "com.apple.mail", "category": "public.app-category.productivity", "title": "Inbox"])),
            ("the app", with("app", ["name": "Notes", "id": "com.apple.Notes"])),
            ("no app", with("app", nil)),
            ("the app's words", with("appTerms", ["Mealou"])),
            ("layout", with("layout", nil)),
            ("a Dictionary word", with("dictionary", ["Conn"])),
            ("the Dictionary's order", with("dictionary", ["Mealou", "Conn"])),
            ("the screen context", with("context", "Orbit")),
            ("the cleanup model", with("postProcessing", "gemma4-e2b")),
            ("cleanup off", with("cleanupEnabled", false)),
            ("the term fix", with("termFix", nil)),
            ("the language setting", with("language", "en")),
            ("the speech model", with("model", "cohere-transcribe-nano")),
        ]
        for (what, request) in changed { expect(digest(request) != base, "\(what) changes the digest") }
        equal(Set(changed.map { digest($0.1) }).count, changed.count, "each change is its own digest")
        expect(digest(stopRequest, cleaner: [4, 0, 1, Int.max]) != base, "the cleanup model was loaded again")
        expect(digest(stopRequest, cleaner: [3, 1, 1, Int.max]) != base, "edits instead of rewrite")
        expect(digest(stopRequest, cleaner: [3, 0, 0, Int.max]) != base, "the profanity filter")
        expect(digest(stopRequest, spoken: "nl") != base, "the language Cohere heard")
        expect(digest(stopRequest, detected: nil) != base && digest(stopRequest, detected: "nl") != base,
               "auto: the language the dictation's text had settled on (a short part falls back to it)")
        // In the window: a tail pass under one digest, the stop under any other, cleans again.
        for (what, request) in changed.prefix(4) {
            let window = SentenceWindow()
            try window.prepareTail(tailRequest("n"), cut: 4 * rate, settings: base, read: read, transcribe: transcribe, settle: mark,
                                   heard: { _ in 1 }, interrupted: { false })
            let count = cleans.count
            _ = try window.finish(tailRequest("n"), read: read, transcribe: transcribe, settle: mark, speech: { _ in 0 }, tailSettings: digest(request))
            equal(cleans.count, count + 1, "\(what): the stop cleans again")
        }

        // Two recordings at once (caller sessions) with edits: a tail pass of recording B never
        // replaces the edits recording A has committed. A's own tail pass reads A's mapping.
        var edits = DictationEdits()
        var made = 0
        let make: () -> EditMapping = { made += 1; return EditMapping() }
        let mapA = edits.mapping(for: "A", make: make)
        _ = mapA.record("we use con daily", proposals: [], choices: [], terms: ["Conn"])
        expect(mapA.entry("we use con daily") != nil, "A committed a sentence's edits")
        let mapB = edits.mapping(for: "B", disposable: true, make: make)
        expect(mapB !== mapA && edits.current?.id == "A" && edits.current?.map === mapA, "B's tail pass got its own mapping; A's stays")
        _ = mapB.record("another sentence", proposals: [], choices: [], terms: [])
        expect(mapA.entry("another sentence") == nil && mapA.entry("we use con daily") != nil, "A's edits are untouched")
        expect(edits.mapping(for: "B", disposable: true, make: make) === mapB && edits.mapping(of: "B", disposable: true) === mapB,
               "within its request B's tail pass keeps its own mapping")
        expect(edits.mapping(of: "B") == nil, "which no other request sees")
        edits.endDisposable()
        expect(edits.mapping(of: "B", disposable: true) == nil && edits.current?.map === mapA, "the request is over: nothing of it stays")
        expect(edits.mapping(for: "B", disposable: true, make: make) !== mapB, "the next tail pass starts afresh")
        edits.endDisposable()
        expect(edits.mapping(for: "A", disposable: true, make: make) === mapA && edits.mapping(for: "A", make: make) === mapA,
               "A's tail pass and A's stop read A's mapping")
        equal(made, 3)
        edits.end("B"); expect(edits.current?.map === mapA, "ending another recording keeps A's")
        // A hint or the stop of B does start B's edits, as before (one dictation's edits at a time).
        let ownB = edits.mapping(for: "B", make: make)
        expect(edits.current?.id == "B" && edits.current?.map === ownB, "B's own request")
        edits.end("B"); expect(edits.current == nil, "ended")
    }

    /// A stand-in model that answers with edits.
    final class EditFake: CleanupModel {
        var replies: [String: String] = [:]
        var calls: [String] = []
        var answersWithEdits: Bool { true }
        func complete(_ text: String, reference: String, before: String, alternatives: [Alternative], deadline: TimeInterval) -> String? {
            calls.append(text)
            return replies[text] ?? "none"
        }
    }

    /// Post-processing by edits (Text/EditMap.swift).
    static func editTests(_ rules: CleanupRules) throws {
        // Parsing: edits, "none", list markers and quotes; anything else is malformed (nil).
        equal(EditPrompt.parse("none"), [])
        equal(EditPrompt.parse(" None. "), [])
        equal(EditPrompt.parse(""), [])
        equal(EditPrompt.parse("Gwen => Qwen\norbit => Orbit"), [Edit(from: "Gwen", to: "Qwen"), Edit(from: "orbit", to: "Orbit")])
        equal(EditPrompt.parse("- re transcribe => re-transcribe\n2. \"double check\" => \"double-check\""),
              [Edit(from: "re transcribe", to: "re-transcribe"), Edit(from: "double check", to: "double-check")])
        equal(EditPrompt.parse("<think>\n\n</think>\n\nquen -> Qwen"), [Edit(from: "quen", to: "Qwen")])
        equal(EditPrompt.parse("uh, => "), [Edit(from: "uh,", to: "")])
        equal(EditPrompt.parse("We use Qwen in the app."), nil, "a rewrite is malformed")
        equal(EditPrompt.parse("a => b => c"), nil)
        equal(EditPrompt.parse(" => Qwen"), nil)
        equal(EditPrompt.parse((1...13).map { "w\($0) => W\($0)" }.joined(separator: "\n")), nil, "too many edits")
        // Scope by rule: a Dictionary term is global (shared end words dropped); the rest local.
        let common: (String) -> Bool = { ["the", "use", "code", "check", "double", "orbit", "here", "in"].contains($0) }
        let scoped = { (from: String, to: String, terms: [String]) in EditMap.scope(Edit(from: from, to: to), terms: terms) }
        equal(scoped("Gwen", "Qwen", ["Qwen"]), Edit(from: "Gwen", to: "Qwen", global: true))
        equal(scoped("use gwen", "use Qwen", ["Qwen"]), Edit(from: "gwen", to: "Qwen", global: true))
        equal(scoped("orbit", "Orbit", ["Orbit"]), Edit(from: "orbit", to: "Orbit", global: true))
        equal(scoped("orbit", "Orbit", []), Edit(from: "orbit", to: "Orbit"), "a common word is a name only by the Dictionary")
        equal(scoped("Gipu", "GitHub", []), Edit(from: "Gipu", to: "GitHub"), "a name outside the Dictionary is local")
        equal(scoped("snappier", "snappy", ["Operator"]), Edit(from: "snappier", to: "snappy"), "only Dictionary terms are global")
        equal(scoped("gwen", "QWEN", ["Qwen"]), Edit(from: "gwen", to: "QWEN"), "only the Dictionary's spelling")
        equal(scoped("the", "The", []), Edit(from: "the", to: "The"))
        equal(scoped("double check", "double-check", []), Edit(from: "double check", to: "double-check"))
        equal(scoped("thanks I'll", "thanks. I'll", []), Edit(from: "thanks I'll", to: "thanks. I'll"))
        equal(scoped("gwen,", "Qwen.", ["Qwen"]), Edit(from: "gwen,", to: "Qwen."), "a punctuation change stays local")
        equal(scoped("Qwen", "Qwen Qwen", ["Qwen Qwen"]), Edit(from: "Qwen", to: "Qwen Qwen"), "never one that applies to its own result")
        // Applying: global edits on whole words in any case; local ones only where they match exactly once.
        let gwen = Edit(from: "gwen", to: "Qwen", global: true)
        equal(EditMap.applyGlobal(gwen, to: "gwen and Gwen, Gwen's, not Gwenyth or re-gwen"), "Qwen and Qwen, Qwen's, not Gwenyth or re-gwen")
        equal(EditMap.applyGlobal(gwen, to: "gwen and Gwen", keep: ["Gwen"]), "Qwen and Gwen", "a word written as a Dictionary term stays")
        equal(EditMap.applyLocal(Edit(from: "the the", to: "the"), to: "Run the the build."), "Run the build.")
        equal(EditMap.applyLocal(Edit(from: "it", to: "it,"), to: "Fix it and test it."), nil, "two matches: not applied")
        equal(EditMap.applyLocal(Edit(from: "ab", to: "AB"), to: "Grab it."), nil, "inside a word: no match")
        equal(EditMap.applyLocal(Edit(from: "uh,", to: ""), to: "So uh, we go."), "So we go.")
        equal(EditMap.applyLocal(Edit(from: "be done", to: "be done."), to: "It must be done."), "It must be done.", "no second full stop")
        equal(EditMap.applyLocal(Edit(from: "is unloaded", to: "is unloaded."), to: "Is it unloaded? Or is unloaded?"), "Is it unloaded? Or is unloaded?")
        equal(EditMap.applyLocal(Edit(from: "deployment steps", to: "deployment step."), to: "Two deployment steps."), "Two deployment step.")
        equal(EditMap.objection(Edit(from: "spawn.", to: "spawn, a"), before: "Spawn. a topology", candidate: "Spawn, a a topology",
                                terms: [], isCommon: common), "repeat")
        equal(EditMap.objection(Edit(from: "D3", to: "DLF"), before: "In D3 code", candidate: "In DLF code", terms: ["DLF"], isCommon: common), "digits")
        equal(EditMap.objection(Edit(from: "Or", to: "Orbit"), before: "Or so", candidate: "Orbit so", terms: ["Orbit"],
                                isCommon: { $0 == "or" }), "common")
        equal(EditMap.objection(Edit(from: "orbit", to: "Orbit"), before: "in orbit", candidate: "in Orbit", terms: ["Orbit"], isCommon: common), nil)
        equal(EditMap.objection(Edit(from: "PM too", to: "PM2"), before: "use PM too", candidate: "use PM2", terms: ["PM2"], isCommon: common), nil)
        equal(EditMap.addsFormatting(Edit(from: "git clone", to: "`git clone`")), true)
        equal(EditMap.addsFormatting(Edit(from: "D3 code", to: "T3 Code")), false)

        // The Dictionary shortlist: sound-alike spans only, with the span; app scope is React's (wordsFor).
        let nick = TermShortlist.index(["Qwen", "Orbit", "Operator", "toolbar", "Grok bot", "Claude", "DLF", "T3", "queue", "PR", "GitHub"])
        let isCommonWord: (String) -> Bool = { ["or", "in", "the", "a", "way", "code", "here", "then", "open", "put", "job", "first", "repo",
                                                "orbit", "queue", "operator", "toolbar", "is", "gone", "there", "are", "like", "this", "case"].contains($0.lowercased()) }
        func shortlist(_ text: String, _ index: TermShortlist.Index = nick) -> [String] {
            TermShortlist.candidates(text, index: index, isCommon: isCommonWord).map { "\($0.heard)=\($0.term)" }
        }
        equal(shortlist("Here in D3 code, the toolbar is gone."), ["D3=T3"])
        equal(shortlist("Then open gwen in the toolbar."), ["gwen=Qwen"])
        equal(shortlist("Perhaps smarter things like Quent in this case."), ["Quent=Qwen"])
        equal(shortlist("Put the job in the queue first."), [], "a word written as the term")
        equal(TermShortlist.candidates("Turn on wire guard, is a test.", index: TermShortlist.index(["WireGuard", "Isa"]), isCommon: { _ in true })
                .map(\.term), ["WireGuard"], "joined words need six letters")
        equal(shortlist("Make sure the PRs are small."), [], "a plural of a term")
        equal(shortlist("Or a way to reuse it."), [], "a common word is not a sound-alike")
        equal(shortlist("Drop it, because in orbit there are too many."), ["orbit=Orbit"])
        equal(shortlist("Open the Gipu repo and ask grok bot."), ["grok bot=Grok bot", "Gipu=GitHub"])
        equal(TermShortlist.line([]), "")
        equal(TermShortlist.line(TermShortlist.candidates("Here in D3 code.", index: nick, isCommon: isCommonWord)), "Terms: \"D3\" may be T3\n")
        // Scale: thousands of terms stay well under a few milliseconds per sentence.
        var generator = SystemRandomNumberGenerator()
        let letters = Array("bcdfgklmnprstvz"), vowels = Array("aeiou")
        let many = (0..<3000).map { _ in String((0..<3).flatMap { _ in [letters.randomElement(using: &generator)!, vowels.randomElement(using: &generator)!] }).capitalized }
        let big = TermShortlist.index(many + ["Qwen", "T3"])
        let sentence = "Could you double check if gwen is unloaded quite quickly, and then open the D3 app in the toolbar again?"
        let clock = ProcessInfo.processInfo.systemUptime
        for _ in 0..<20 { _ = TermShortlist.candidates(sentence, index: big, isCommon: isCommonWord) }
        let perSentence = (ProcessInfo.processInfo.systemUptime - clock) / 20
        expect(perSentence < 0.02, "shortlist with 3000 terms: \(perSentence) s per sentence")
        print("whisper-checks: shortlist with 3002 terms: \(String(format: "%.2f", perSentence * 1000)) ms per sentence")

        // The pipeline: each edit passes the guard on its own; formatting and answers are dropped.
        let model = EditFake()
        let terms = ["Qwen", "Orbit", "Operator", "toolbar", "Grok bot", "Claude", "DLF", "T3", "queue", "PR"]
        let processor = PostProcessor(model: model, rules: rules, terms: terms)
        // The maintainer's dictation: Cohere wrote "D3 code"; the Dictionary has T3.
        // Only the term is taken from the edit (no capital edits): "D3 code => T3 Code" applies as D3 => T3.
        model.replies["Here in D3 code, the toolbar is gone."] = "D3 code => T3 Code"
        var mapping = EditMapping(isCommon: common)
        let t3 = processor.runEdits("Here in D3 code, the toolbar is gone.", language: "en", mapping: mapping)
        equal(t3.text, "Here in T3 code, the toolbar is gone."); equal(t3.status, .cleaned)
        equal(t3.edits, [Edit(from: "D3", to: "T3", global: true)])
        model.replies["Run git clone and open it in orbit."] = "git clone => `git clone`\nopen it in orbit => open it in Orbit\nopen it => open it right now please"
        let mixed = processor.runEdits("Run git clone and open it in orbit.", language: "en", mapping: mapping)
        equal(mixed.text, "Run git clone and open it in Orbit.", "formatting and an inserted phrase are dropped, the name stays")
        equal(mixed.edits, [Edit(from: "orbit", to: "Orbit", global: true)])
        model.replies["Take the second ones and log in to gwen the regular way."] =
            "second ones => second one\nin the regular => in regular\ntake the => Take the"
        let words = processor.runEdits("Take the second ones and log in to gwen the regular way.", language: "en", mapping: mapping)
        equal(words.text, "Take the second ones and log in to gwen the regular way.", "no word changes, not even small ones")
        equal(words.reason, "task")
        model.replies["Sure thing, gwen."] = "Here is the corrected text: Sure thing!"
        let malformed = processor.runEdits("Sure thing, gwen.", language: "en", mapping: mapping)
        equal(malformed.text, "Sure thing, gwen."); equal(malformed.status, .kept); equal(malformed.reason, "malformed")
        model.replies["My gwen build works."] = "My gwen build => Your Qwen build"
        equal(processor.runEdits("My gwen build works.", language: "en", mapping: mapping).text, "My Qwen build works.", "only the term is taken")
        // Only the task: no hyphen, comma, capital or punctuation edits.
        let calls = model.calls.count
        model.replies["Can you check if the grok bot app Is still running."] = "grok bot => Grok bot\napp Is => app is\nrunning. => running?\nthe => The"
        let task = processor.runEdits("Can you check if the grok bot app Is still running.", language: "en", mapping: mapping)
        equal(task.text, "Can you check if the Grok bot app Is still running."); equal(model.calls.count, calls + 1)
        // Stutters: a repeated word sends the sentence to the model; removing it is the task.
        model.replies["Run the the build."] = "the the build => the build"
        equal(processor.runEdits("Run the the build.", language: "en", mapping: mapping).text, "Run the build.")
        let deduped = EditMap.withoutRepeats("I, I think the the build is done")
        equal(deduped.text, "I think the build is done"); equal(deduped.removed, 2)
        equal(EditMap.narrow(Edit(from: "I, I think", to: "I think"), candidates: []), Edit(from: "I, I think", to: "I think"))
        equal(EditMap.narrow(Edit(from: "doen want", to: "doen, want"), candidates: []), nil)
        equal(EditMap.narrow(Edit(from: "set up", to: "set-up"), candidates: []), nil)
        // The maintainer's dictation: words outside the shortlist never change, screen words never come in.
        let screen = PostProcessor(model: model, rules: rules, terms: terms + ["Droinat", "snappy"], dictionary: terms)
        model.replies["Or maybe the Operator version is up to date, and OperatorDev just feels snappier."] = "Operator => Droinat\nsnappier => snappy"
        let droinat = screen.runEdits("Or maybe the Operator version is up to date, and OperatorDev just feels snappier.", language: "en",
                                      mapping: EditMapping(isCommon: common))
        equal(droinat.text, "Or maybe the Operator version is up to date, and OperatorDev just feels snappier.")
        equal(droinat.shortlist, [], "screen words are not candidates")
        // No candidates and no repeated word: the model is skipped.
        let before = model.calls.count, skipped = mapping.skipped
        let plain = processor.runEdits("Fine, look at the web ui and the set up.", language: "en", mapping: mapping)
        equal(plain.status, .unchanged); equal(plain.text, "Fine, look at the web ui and the set up.")
        equal(model.calls.count, before, "no model call without candidates"); equal(mapping.skipped, skipped + 1)
        equal(EditMap.needsModel("Fine.", candidates: []), false)
        equal(processor.runEdits("Hallo wereld.", language: "fr", mapping: mapping).status, .skipped)
        // run() with an edits model uses them too (a mapping of its own).
        equal(processor.run("Here in D3 code, the toolbar is gone.", language: "en").text, "Here in T3 code, the toolbar is gone.")

        // The mapping across re-transcriptions: seen text is never sent again; the model sees new
        // text with the global edits known so far; later global edits reach earlier text.
        mapping = EditMapping(isCommon: common)
        model.calls = []
        model.replies = ["Then open gwen in the toolbar.": "gwen => Qwen"]
        let first = processor.runEdits("Start orbit and gwen.", language: "en", mapping: mapping)
        equal(first.status, .unchanged, "the model missed both names here")
        let second = processor.runEdits("Then open gwen in the toolbar.", language: "en", mapping: mapping)
        equal(second.text, "Then open Qwen in the toolbar.")
        let again = processor.runEdits("Then open gwen in the toolbar.", language: "en", mapping: mapping)
        equal(again.text, "Then open Qwen in the toolbar."); equal(model.calls.count, 2, "a re-transcribed sentence is not sent again")
        equal(mapping.reused, 1)
        _ = processor.runEdits("And gwen once more in orbit.", language: "en", mapping: mapping)
        equal(model.calls.last, "And Qwen once more in orbit.", "the model sees known global edits applied")
        let redone = PostProcessor.rerender(first, mapping: mapping)
        equal(redone.text, "Start orbit and Qwen."); equal(redone.status, .cleaned)
        equal(redone.edits, [Edit(from: "gwen", to: "Qwen", global: true)])
        let summary = PostProcessor.combine(original: "Start orbit and gwen. Then open gwen in the toolbar.", parts: [redone, second])
        equal(summary.text, "Start orbit and Qwen. Then open Qwen in the toolbar.")
        equal((summary.summary["edits"] as? [[String: Any]])?.map { $0["from"] as? String ?? "" }, ["gwen"])
        equal((summary.summary["edits"] as? [[String: Any]])?.first?["scope"] as? String, "global")

        // The window's stop: a sentence the model has seen goes alone (no call), unseen ones together.
        let rate = SentenceWindow.rate
        let recording = [Int16](repeating: 600, count: rate * 8)
        func read(_ start: Int, _ end: Int?) throws -> [Int16] {
            let stop = min(end ?? recording.count, recording.count)
            return start < stop ? Array(recording[start..<stop]) : []
        }
        let heard = [3 * rate: "Open gwen now.", 8 * rate: "First part here. Open gwen now. Last one."]
        func transcribe(_ samples: [Int16]) throws -> String { heard[samples.count] ?? "" }
        mapping = EditMapping(isCommon: common)
        model.calls = []
        model.replies = ["Open gwen now.": "gwen => Qwen"]
        let settle: SentenceWindow.Settle = { raw, context, _ in
            SentenceWindow.Sentence(raw: raw, text: raw, outcome: processor.runEdits(raw, language: "en", before: context.joined(separator: " "),
                                                                                   mapping: mapping))
        }
        let window = SentenceWindow()
        let request: [String: Any] = ["requestId": "e", "model": "cohere-transcribe", "language": "en", "dictionary": [Any](), "context": ""]
        try window.update(request, cut: 3 * rate, end: 3 * rate + 3200, hard: false, read: read, transcribe: transcribe, settle: settle)
        equal(model.calls, ["Open gwen now."], "an open sentence is cleaned ahead")
        let done = try window.finish(request, read: read, transcribe: transcribe, settle: settle, seen: { mapping.entry($0) != nil },
                                     speech: { Double(max(0, recording.count - $0)) / Double(rate) })
        equal(model.calls, ["Open gwen now."], "only unseen text with candidates reaches the model (none here)")
        equal(done.sentences.map(\.final), ["First part here.", "Open Qwen now.", "Last one."])
        equal(done.stats["stopSeen"] as? Int, 1); equal(done.stats["stopCleaned"] as? Int, 2)
    }

    /// A stand-in model that decides proposals: `choices[text]`, else keep everything.
    final class DecisionFake: CleanupModel {
        var choices: [String: [Int]] = [:]
        /// Without `choices[text]`: this option for every proposal (the last one when out of range), else keep.
        var take: Int?
        var timedOut = false
        var calls: [(text: String, proposals: [Proposal])] = []
        var answersWithEdits: Bool { true }
        var decides: Bool { true }
        func complete(_ text: String, reference: String, before: String, alternatives: [Alternative], deadline: TimeInterval) -> String? { nil }
        var apps: [DecisionApp?] = []
        func decide(_ text: String, proposals: [Proposal], app: DecisionApp?, before: String) -> [Int]? {
            apps.append(app)
            calls.append((text, proposals))
            if timedOut { return nil }
            return choices[text] ?? proposals.map { p in take.map { min($0, p.options.count) } ?? 0 }
        }
    }

    /// A stand-in rewrite model that also decides variants: `choices[text]`, else keep.
    final class VariantRewriteFake: CleanupModel {
        var choices: [String: [Int]] = [:]
        var timedOut = false
        var decided: [[Proposal]] = []
        var calls: [String] = []
        var offered: [[Alternative]] = []
        var replies: [String: String] = [:]
        var decidesVariants: Bool { true }
        func decide(_ text: String, proposals: [Proposal], app: DecisionApp?, before: String) -> [Int]? {
            decided.append(proposals)
            if timedOut { return nil }
            return choices[text] ?? proposals.map { _ in 0 }
        }
        func complete(_ text: String, reference: String, before: String, alternatives: [Alternative], deadline: TimeInterval) -> String? {
            calls.append(text)
            offered.append(alternatives)
            return replies[text] ?? text
        }
    }

    /// Dictionary notes and sounds-like variants (Text/TermNotes.swift): a heard variant
    /// is proposed, never replaced by default, and only its sentence gets the Note line.
    static func termNotesTests(_ vocabulary: Vocabulary, _ rules: CleanupRules) throws {
        let isCommon: (String) -> Bool = { vocabulary.isCommonWord($0, language: "en") || vocabulary.isCommonWord($0, language: "nl") }
        let isVeryCommon: (String) -> Bool = { vocabulary.isVeryCommonWord($0, language: "en") || vocabulary.isVeryCommonWord($0, language: "nl") }
        let terms = ["Conn", "Mealou", "Qwen"]
        let details: [String: Any] = [
            "conn": ["note": "  our agent development   environment. \"Merge it in main for Conn.\" ", "soundsLike": ["Con", "kahn", "con", "Conn", "", "a b c d", 3]],
            "Qwen": ["note": "", "soundsLike": []],
            "Unknown": ["note": "not in the Dictionary", "soundsLike": ["x"]],
        ]
        let notes = TermNotes.parse(details, dictionary: terms)
        equal(notes, [TermNotes.Entry(term: "Conn", note: "our agent development environment. \"Merge it in main for Conn.\"", variants: ["con", "kahn"])],
              "parsed: cleaned, deduped, the term itself and empty entries dropped")
        equal(TermNotes.parse(nil, dictionary: terms), [])
        equal(TermNotes.parse(["Conn": ["note": String(repeating: "a", count: 500)]], dictionary: terms).first?.note.count, TermNotes.maxNote)

        // Whole words only, any case, a kept possessive.
        func heard(_ text: String) -> [String] { TermNotes.matches(text, notes).map { $0.heard + $0.suffix } }
        equal(heard("Merge it for con."), ["con"])
        equal(heard("Open KAHN and Con's settings."), ["KAHN", "Con's"])
        equal(heard("pros and cons, a cone, icon"), [], "never inside another word")
        equal(heard("Conn is fine."), [], "already written as the term")

        let index = TermShortlist.index(terms)
        func proposals(_ text: String) -> [Proposal] {
            TermDecision.proposals(text, index: index, termFix: terms, isCommon: isCommon, isVeryCommon: isVeryCommon, notes: notes)
        }
        let merge = proposals("Could you merge it in the main branch for con?")
        equal(merge.map(\.heard), ["con"]); equal(merge.first?.options, ["Conn"])
        equal(merge.first?.variant, true); equal(merge.first?.strong, false, "a variant is never replaced by default")
        equal(merge.first?.meanings, ["Conn means: our agent development environment. \"Merge it in main for Conn.\""])
        let kahn = proposals("Open kahn and start a thread.")
        equal(kahn.first?.options.first, "Conn"); equal(kahn.first?.strong, false, "not even a non-word variant")
        equal(TermDecision.replaceStrong("Open kahn and start a thread.", kahn).text, "Open kahn and start a thread.")
        // Without notes, nothing changes: no variant proposals, no meanings.
        let plain = TermDecision.proposals("Merge it for con.", index: index, termFix: terms, isCommon: isCommon, isVeryCommon: isVeryCommon)
        expect(plain.allSatisfy { !$0.variant && $0.meanings.isEmpty }, "no notes: no variant fields")
        // A sound-alike without a variant keeps its default replacement.
        let milu = proposals("Open the Milu repo.")
        equal(milu.first?.strong, true); equal(milu.first?.meanings, [])

        // The Note line: only in this sentence's part, after Unsure, before Text.
        func text(_ pieces: [CleanupPrompt.Piece]) -> String {
            pieces.compactMap { if case .text(let t) = $0 { return t } else { return nil } }.first ?? ""
        }
        let saved = DecisionPrompt.parts
        DecisionPrompt.parts = []
        equal(text(DecisionPrompt.part("Merge it for con.", merge)),
              "Note: Conn means: our agent development environment. \"Merge it in main for Conn.\"\nText: Merge it for con.\n1. \"con\": 0 con, 1 Conn")
        equal(text(DecisionPrompt.part("Open the Milu repo.", milu)).hasPrefix("Text: "), true, "no note: the part is as before")
        DecisionPrompt.parts = saved
        let alt = Alternative(heard: "con", options: ["Conn"], gap: 0, notes: merge[0].meanings)
        equal(text(CleanupPrompt.part("Merge it for con.", before: "", alternatives: [alt])),
              "Unsure: \"con\" (or \"Conn\")\nNote: Conn means: our agent development environment. \"Merge it in main for Conn.\" Write that term when the text fits this; keep the heard word only when it clearly means something else.\nText: Merge it for con.")
        equal(TermNotes.line(["a", "b", "c"]), "Note: a\nNote: b\n", "at most two notes per sentence")
        // The fixed prefix teaches the Note line with a made-up word, never a real Dictionary word.
        let prefix = DecisionPrompt.fixedPrefix().compactMap { if case .text(let t) = $0 { return t } else { return nil } }.joined()
        expect(prefix.contains("A Note line") && prefix.contains("Note: Vale means:") && !prefix.contains("Conn"), "system line and Vale examples")

        // Rewrite: the variant is offered as an alternative with its note; the guard accepts the swap
        // and a kept heard word alike. Without the term fix, only variants are proposed.
        let model = FakeModel()
        model.replies["Merge it for con."] = "Merge it for Conn."
        let processor = PostProcessor(model: model, rules: rules, terms: terms)
        processor.common = (isCommon, isVeryCommon)
        processor.notes = notes
        let out = processor.run("Merge it for con.", language: "en")
        equal(out.text, "Merge it for Conn."); equal(out.status, .cleaned)
        equal(model.offered.last?.first?.notes, merge[0].meanings)
        model.replies["The con artist left."] = "The con artist left."
        equal(processor.run("The con artist left.", language: "en").text, "The con artist left.")
        equal(model.offered.last?.map(\.heard), ["con"], "the closer look is offered, not forced")
        let miluOut = processor.run("Open the Milu repo.", language: "en")
        equal(miluOut.text, "Open the Milu repo.", "without the term fix no sound-alike proposals")

        // Rewrite with the variant check: the decision settles the variant first; the rewrite then
        // gets the term or the heard word, and no hint or note for it.
        let checker = VariantRewriteFake()
        let checked = PostProcessor(model: checker, rules: rules, terms: terms)
        checked.common = (isCommon, isVeryCommon)
        checked.termFix = terms
        checked.notes = notes
        checker.choices["Merge it for con."] = [1]
        let swapped = checked.run("Merge it for con.", language: "en")
        equal(swapped.text, "Merge it for Conn."); equal(swapped.status, .cleaned)
        equal(checker.decided.last?.map(\.heard), ["con"], "only the variant goes to the decision")
        equal(checker.calls.last, "Merge it for Conn.", "the rewrite gets the decided text")
        equal(checker.offered.last?.map(\.heard), [], "no hint for a settled variant")
        equal(swapped.applied.map { "\($0.heard)→\($0.chosen)" }, ["con→Conn"])
        let kept = checked.run("The con artist left.", language: "en")
        equal(kept.text, "The con artist left."); equal(checker.offered.last?.map(\.heard), [], "kept: no hint either")
        checker.replies["The con artist left."] = "The Conn artist left."
        equal(checked.run("The con artist left.", language: "en").text, "The con artist left.", "the rewrite cannot undo a kept variant")
        equal(TermNotes.keep("Conn called. And Conn.", input: "con called. and con.", kept: [("con", "Conn")]), "Con called. And con.")
        equal(TermNotes.keep("Merge it for Conn.", input: "Merge it for Conn.", kept: [("con", "Conn")]), "Merge it for Conn.", "a term already there stays")
        checker.decided = []
        _ = checked.run("Open the Milu repo.", language: "en")
        equal(checker.decided.count, 0, "no variant: no decision call")
        // A disposable call that is ended (a tail pass, CleanupInterrupt): ended before the
        // decision, neither the decision nor the rewrite runs; ended during the decision, its
        // answer is dropped and no rewrite follows. Either way the outcome is one to discard.
        let decidedBefore = checker.decided.count, rewrittenBefore = checker.calls.count
        CleanupInterrupt.check = { true }
        let endedFirst = checked.run("Merge it for con.", language: "en")
        equal(endedFirst.status, .timeout); equal(endedFirst.reason, "interrupted"); equal(endedFirst.text, "Merge it for con.")
        equal(checker.decided.count, decidedBefore, "no decision call"); equal(checker.calls.count, rewrittenBefore, "no rewrite call")
        var asked = 0
        CleanupInterrupt.check = { asked += 1; return asked > 1 }
        let endedDuring = checked.run("Merge it for con.", language: "en")
        equal(checker.decided.count, decidedBefore + 1, "the decision ran")
        equal(endedDuring.status, .timeout); equal(endedDuring.text, "Merge it for con.", "the decision's answer (Conn) is dropped")
        equal(endedDuring.applied.count, 0); equal(checker.calls.count, rewrittenBefore, "no rewrite after an ended decision")
        CleanupInterrupt.check = { false }
        equal(checked.run("Merge it for con.", language: "en").text, "Merge it for Conn.", "not ended: as without a check")
        CleanupInterrupt.check = nil
        // Mixed languages with "auto" (review of PR #42): the stop has an edit mapping, so before
        // its cleanup call it resolves each new sentence's language, and a clear one ("Danke.") is
        // what the joined call inherits. A tail pass has only its own mapping for the request and
        // must resolve the same sentences in the same order: the same language, the same
        // Dictionary proposals, the same text. Without a mapping nothing was resolved first.
        do {
            let sentences = ["Push to con.", "Danke."]
            let joined = Sentences.join(sentences)
            enum Flow { case stop, tail, tailWithoutMapping }
            func cleanup(_ flow: Flow, edits: inout DictationEdits) -> (language: String, text: String, status: PostOutcome.Status, decided: [[String]], settled: String?) {
                let model = VariantRewriteFake()
                model.choices[joined] = [1]
                let processor = PostProcessor(model: model, rules: rules, terms: terms)
                processor.common = (isCommon, isVeryCommon); processor.termFix = terms; processor.notes = notes
                var languages = DictationLanguages()
                // The worker's order: a post-processor first (it takes the mapping), then `seen`
                // for every new sentence, then the one cleanup call for the unseen ones.
                if flow != .tailWithoutMapping { _ = edits.mapping(for: "x", disposable: flow == .tail) { EditMapping() } }
                var unseen: [String] = []
                for sentence in sentences {
                    let known = edits.seen(sentence, id: "x", disposable: flow != .stop,
                                           resolve: { languages.resolve("auto", text: $0, id: "x") },
                                           clean: { Cleanup.cleanTranscript($0, language: $1, rules: rules) })
                    if !known { unseen.append(sentence) }
                }
                equal(unseen, sentences)
                let language = languages.resolve("auto", text: joined, id: "x")
                let outcome = processor.run(joined, language: language)
                return (language, outcome.text, outcome.status, model.decided.map { $0.map(\.heard) }, languages["x"])
            }
            var stopEdits = DictationEdits(), tailEdits = DictationEdits(), bare = DictationEdits()
            // Another recording's committed edits are there while the tail pass runs.
            let committed = tailEdits.mapping(for: "other") { EditMapping() }
            let stop = cleanup(.stop, edits: &stopEdits)
            let tail = cleanup(.tail, edits: &tailEdits)
            equal(tail.language, stop.language, "the tail pass cleans in the stop's language")
            equal(tail.decided, stop.decided, "the same Dictionary proposals reach the model")
            equal(tail.text, stop.text); equal(tail.status, stop.status); equal(tail.settled, stop.settled)
            expect(tailEdits.current?.id == "other" && tailEdits.current?.map === committed, "the other recording's edits are untouched")
            tailEdits.endDisposable()
            expect(tailEdits.mapping(of: "x", disposable: true) == nil, "the tail pass's mapping ends with its request")
            // What made the difference: the sentence with the clear language, resolved first.
            equal(TextLanguage.resolve("auto", text: "Danke."), "de")
            equal(stop.language, "de", "the joined call inherits it"); equal(stop.status, .skipped); equal(stop.decided.count, 0)
            let before = cleanup(.tailWithoutMapping, edits: &bare)
            expect(before.language != stop.language && before.decided != stop.decided,
                   "without a mapping (the regression) the tail pass decided a proposal the stop never makes: \(before.language) \(before.decided)")
            // One language: nothing to inherit, and both flows agree as before.
            var a = DictationEdits(), b = DictationEdits()
            var english = DictationLanguages()
            equal(english.resolve("auto", text: "Please push this to the main branch today.", id: "y"), "en")
            equal(english.resolve("auto", text: "Milu", id: "y"), "en", "a short part inherits the dictation's language")
            equal(english.resolve("en", text: "Danke.", id: "y"), "en", "a fixed language is never resolved"); equal(english["y"], "en")
            _ = a.mapping(for: "y") { EditMapping() }
            expect(a.seen("Milu", id: "y", resolve: { $0 }, clean: { text, _ in text }) == false && b.seen("Milu", id: "y", resolve: { _ in fatalError("no mapping: no resolution") }, clean: { text, _ in text }) == false, "seen without an entry, and without a mapping")
        }

        // A tail pass keeps no ended outcome: the stop makes the call itself.
        do {
            let rate = SentenceWindow.rate
            let audio = [Int16](repeating: 600, count: rate * 3)
            let request: [String: Any] = ["requestId": "v", "model": "cohere-transcribe", "language": "en", "dictionary": terms, "context": ""]
            let window = SentenceWindow()
            var interrupt = true
            let settle: SentenceWindow.Settle = { raw, _, _ in
                CleanupInterrupt.check = { interrupt }
                defer { CleanupInterrupt.check = nil }
                return SentenceWindow.Sentence(raw: raw, text: raw, outcome: checked.run(raw, language: "en"))
            }
            let read: SampleSource = { start, end in Array(audio[start..<min(end ?? audio.count, audio.count)]) }
            try window.prepareTail(request, cut: 2 * rate, settings: "s", read: read, transcribe: { _ in "Merge it for con." }, settle: settle,
                                   heard: { _ in 1 }, interrupted: { false })
            equal(window.stats.tailCleaned, 0); equal(window.stats.tailStopped, 1, "the ended decision left nothing")
            interrupt = false
            let ended = try window.finish(request, read: read, transcribe: { _ in "Merge it for con." }, settle: settle, speech: { _ in 1 }, tailSettings: "s")
            equal(ended.sentences.map(\.final), ["Merge it for Conn."], "the stop decided and rewrote itself")
            equal((ended.stats["tail"] as? [String: Any])?["stopCleanupCalls"] as? Int, 1)
        }
        checker.timedOut = true
        _ = checked.run("Push it to con.", language: "en")
        equal(checker.offered.last?.map(\.heard), ["con"], "no answer: the variant stays a hint")

        // Decisions: the model sees the variant and decides; keeping it changes nothing.
        let fake = DecisionFake()
        let decider = PostProcessor(model: fake, rules: rules, terms: terms)
        decider.termFix = terms
        decider.notes = notes
        let mapping = EditMapping(isCommon: isCommon, isVeryCommon: isVeryCommon)
        equal(decider.runEdits("The con artist left.", language: "en", mapping: mapping).text, "The con artist left.")
        equal(fake.calls.last?.proposals.first?.variant, true)
        fake.take = 1
        equal(decider.runEdits("Merge it for con today.", language: "en", mapping: mapping).text, "Merge it for Conn today.")

        // Auto language resolution (Cohere Transcribe 2 native <|unklang|>): English and Dutch
        // still run termProposals (replaceStrong + variant decisions), while detected other
        // languages (French, German) skip English/Dutch Dictionary proposals.
        equal(TextLanguage.resolve("auto", text: "If I mention Milu and Hauser, does it get picked up?"), "en")
        equal(TextLanguage.resolve("auto", text: "Ik denk dat we voor het Hauzer project eerst testen."), "nl")
        equal(TextLanguage.resolve("auto", text: "Bonjour, comment allez-vous aujourd'hui?"), "fr")
        equal(TextLanguage.resolve("auto", text: "Milu", fallback: "nl"), "nl", "short fragment inherits dictation language")
        equal(TextLanguage.resolve("en", text: "Bonjour, comment allez-vous?"), "en", "fixed language is preserved")

        let autoChecker = VariantRewriteFake()
        let autoChecked = PostProcessor(model: autoChecker, rules: rules, terms: ["Mealou", "Hauzer", "Conn"])
        autoChecked.common = (isCommon, isVeryCommon)
        autoChecked.termFix = ["Mealou", "Hauzer", "Conn"]
        autoChecked.notes = TermNotes.parse(["Mealou": ["note": "When talking about projects", "soundsLike": ["milu"]]],
                                            dictionary: ["Mealou", "Hauzer", "Conn"])
        autoChecker.choices["If I mention Milu and Hauser, does it work?"] = [1]
        let autoEn = autoChecked.run("If I mention Milu and Hauser, does it work?", language: "auto")
        equal(autoEn.text, "If I mention Mealou and Hauzer, does it work?", "auto English runs both variant decision and replaceStrong")
        equal(autoChecker.decided.last?.map(\.heard), ["Milu"])
        let autoNl = autoChecked.run("Ik praat over projecten als Milou en Hauser vandaag.", language: "auto")
        equal(autoNl.text, "Ik praat over projecten als Mealou en Hauzer vandaag.", "auto Dutch runs replaceStrong")
        let autoFr = autoChecked.run("Bonjour, comment allez-vous avec Milou aujourd'hui?", language: "auto")
        equal(autoFr.status, .skipped); equal(autoFr.reason, "language", "auto French still skips en/nl cleanup when profanity filter is off")

        // Multi-word OCR phrases containing a near-collision with a Dictionary word are dropped.
        let ocrPicked = vocabulary.cleanupDetails(context: "mention Milu and normal widget\n", dictionary: ["Mealou"],
                                                  tokenizer: Characters(), language: "auto")
        expect(!ocrPicked.terms.contains { $0.lowercased().contains("milu") }, "multi-word OCR phrase colliding with Dictionary is dropped")

        // Weaker 1-consonant-off matches (like "modal" ≈ "Mealou") stay hints instead of default
        // replacements, and strong replacements preserve their Dictionary notes for the model.
        let modalNotes = TermNotes.parse(["Mealou": ["note": "Do not replace for \"modal\".", "soundsLike": []]], dictionary: ["Mealou"])
        let modalProps = TermDecision.proposals("Open a modal on the dashboard.", index: TermShortlist.index(["Mealou"]),
                                                termFix: ["Mealou"], isCommon: isCommon, isVeryCommon: isVeryCommon, notes: modalNotes)
        expect(modalProps.allSatisfy { !$0.strong }, "1-consonant-off match 'modal' is never force-replaced")
        equal(TermDecision.replaceStrong("Open a modal on the dashboard.", modalProps).text, "Open a modal on the dashboard.")
        let strongNoted = TermDecision.proposals("Check Milou.", index: TermShortlist.index(["Mealou"]),
                                                 termFix: ["Mealou"], isCommon: isCommon, isVeryCommon: isVeryCommon, notes: modalNotes)
        equal(TermDecision.replaceStrong("Check Milou.", strongNoted).proposals.first?.meanings,
              ["Mealou means: Do not replace for \"modal\"."], "replaceStrong preserves Dictionary notes")
    }

    /// Context-aware Dictionary decisions (Text/TermDecision.swift): matchers propose, the model decides.
    static func decisionTests(_ vocabulary: Vocabulary, _ rules: CleanupRules) throws {
        let isCommon: (String) -> Bool = { vocabulary.isCommonWord($0, language: "en") || vocabulary.isCommonWord($0, language: "nl") }
        let isVeryCommon: (String) -> Bool = { vocabulary.isVeryCommonWord($0, language: "en") || vocabulary.isVeryCommonWord($0, language: "nl") }
        let terms = ["Qwen", "Gwen", "Orbit", "T3 Code", "T3", "GitHub", "toolbar", "PR"]
        let index = TermShortlist.index(terms)
        func proposals(_ text: String, termFix: [String]? = nil) -> [String] {
            TermDecision.proposals(text, index: index, termFix: termFix, isCommon: isCommon, isVeryCommon: isVeryCommon)
                .map { "\($0.heard)=\($0.options.joined(separator: "/"))" }
        }
        // Several candidates for one span; a word with a term's letters in another case may be
        // another term; names at a sentence start; a possessive; a phrase term; repeats.
        equal(proposals("Have Quen call me back."), ["Quen=Qwen/Gwen"])
        equal(proposals("Ask Gwen to review the PR."), [], "a word written as a term is never asked")
        equal(proposals("Ask gwen to review the PR."), ["gwen=Gwen/Qwen"])
        equal(proposals("Quinn joined the call."), ["Quinn=Qwen"])
        equal(proposals("Check orbit's dashboard."), ["orbit=Orbit's"])
        equal(proposals("The satellite is in orbit."), ["orbit=Orbit"])
        equal(proposals("Open it in D3 code.", termFix: terms), ["D3 code=T3 Code"])
        equal(proposals("Push the branch to Gipu."), ["Gipu=GitHub"])
        equal(proposals("Run the the build, then Orbit and GitHub.", termFix: terms), ["the the=the"], "terms written right are not proposed")
        equal(proposals("Then Qwen runs."), [], "not even when another term sounds alike")
        equal(proposals("Fine, look at the web ui."), [])
        // A short name against a longer term (2/3 of its letters), capitalized or as Cohere wrote it (2026-10-19).
        let mealou = ["Mealou", "Orbit"]
        let mealouIndex = TermShortlist.index(mealou)
        func mealouProposals(_ text: String) -> [String] {
            TermDecision.proposals(text, index: mealouIndex, termFix: mealou, isCommon: isCommon, isVeryCommon: isVeryCommon).map { "\($0.heard)=\($0.options.joined(separator: "/"))" }
        }
        equal(TermFix.matches("And also when I say Milo.", dictionary: mealou, isCommon: isCommon, isVeryCommon: isVeryCommon).map(\.change.term), ["Mealou"])
        equal(mealouProposals("And also when I say Milo."), ["Milo=Mealou"])
        equal(mealouProposals("And also when I say milo."), ["milo=Mealou"], "lowercase: Qwen decides")
        equal(mealouProposals("We had the meeting on Monday."), [], "very common words stay")
        // Doubled letters are sound-alikes, never an exact match that bypasses common-word guards.
        let ordinaryTerms = ["Ann", "Mann", "Webb", "Carr", "Conn"]
        let ordinaryIndex = TermShortlist.index(ordinaryTerms)
        let ordinaryModel = DecisionFake()
        let ordinaryProcessor = PostProcessor(model: ordinaryModel, rules: rules, terms: ordinaryTerms)
        ordinaryProcessor.termFix = ordinaryTerms
        for word in ["an", "man", "web", "car", "con"] {
            for text in [word, word.capitalized, "Check the \(word)."] {
                equal(TermDecision.proposals(text, index: ordinaryIndex, termFix: ordinaryTerms,
                      isCommon: isCommon, isVeryCommon: isVeryCommon), [], "ordinary doubled-letter word: \(text)")
                equal(TermShortlist.candidates(text, index: ordinaryIndex, isCommon: isCommon, isVeryCommon: isVeryCommon), [])
                _ = ordinaryProcessor.runEdits(text, language: "en", mapping: EditMapping(isCommon: isCommon, isVeryCommon: isVeryCommon))
            }
        }
        for text in ["A con artist.", "Open Conn now."] {
            equal(TermDecision.proposals(text, index: ordinaryIndex, termFix: ordinaryTerms,
                  isCommon: isCommon, isVeryCommon: isVeryCommon), [])
        }
        equal(ordinaryModel.calls.count, 0, "ordinary words do not spend Qwen calls")
        equal(TermDecision.proposals("Furl", index: TermShortlist.index(["Furrl"]), termFix: ["Furrl"],
                                     isCommon: { $0.lowercased() == "furl" }, isVeryCommon: { _ in false }), [],
              "even less frequent common words cannot match by doubled letters")
        let crowded = "An app, an idea, an issue, an hour, an end, and Milu."
        let crowdTerms = ["Ann", "Mealou"]
        let crowdProposals = TermDecision.proposals(crowded, index: TermShortlist.index(crowdTerms), termFix: crowdTerms,
                                                  isCommon: isCommon, isVeryCommon: isVeryCommon)
        equal(crowdProposals.map(\.heard), ["Milu"], "common words cannot fill the five proposal slots")
        equal(TermDecision.replaceStrong(crowded, crowdProposals).text,
              "An app, an idea, an issue, an hour, an end, and Mealou.")
        let doubled = TermShortlist.candidates("Fub", index: TermShortlist.index(["Fubb"]), isCommon: { _ in false })
        equal(doubled.map(\.term), ["Fubb"], "non-word doubled-letter sound-alikes still match")
        equal(doubled.map(\.same), [false], "doubled letters do not rank as exact matches")

        let rewriter = FakeModel()
        let rewriting = PostProcessor(model: rewriter, rules: rules, terms: mealou, clock: { rewriter.now })
        rewriter.replies = ["And also when I say milo.": "And also when I say Mealou."]
        _ = rewriting.run("And also when I say milo.", language: "en")
        equal(rewriter.offered.last ?? [], [], "without the term fix: no hint")
        rewriting.termFix = mealou
        rewriting.common = (isCommon, isVeryCommon)
        let rewritten = rewriting.run("And also when I say milo.", language: "en")
        equal(rewriter.offered.last ?? [], [Alternative(heard: "milo", options: ["Mealou"], gap: 0)])
        equal(rewritten.status, .cleaned); equal(rewritten.text, "And also when I say Mealou.")

        // Replaced by default: heard words that are not a word, with one Dictionary
        // term, go in before Qwen runs; Qwen keeps the term or goes back to the name.
        let milu = ["Mealou", "Hauzer", "Orbit"]
        let miluIndex = TermShortlist.index(milu)
        let strong = TermDecision.proposals("And Milu and Hauser's app.", index: miluIndex, termFix: milu, isCommon: isCommon, isVeryCommon: isVeryCommon)
        equal(strong.map(\.strong), [true, true])
        let replaced = TermDecision.replaceStrong("And Milu and Hauser's app.", strong)
        equal(replaced.text, "And Mealou and Hauzer's app.")
        equal(replaced.proposals.map { "\(replaced.text[$0.range])\($0.suffix) \($0.options.joined()) \($0.replaced ?? "")" },
              ["Mealou Milu Milu", "Hauzer's Hauser's Hauser"])
        equal(TermDecision.threshold(replaced.proposals[0]), DecisionPrompt.backThreshold, "going back needs a clear answer")
        equal(TermDecision.choose([0.25, 0.75], threshold: DecisionPrompt.backThreshold), 0)
        // The exact selection boundaries used by Cleaner (logits) and ServerCleaner (wire reply).
        // One batch mixes an ordinary proposal and one that would undo a default replacement.
        let ordinaryProposal = strong[0]
        let defaultProposal = replaced.proposals[0]
        for (probability, expectedBack) in [(0.75, 0), (0.81, 1)] {
            let p = [1 - probability, probability]
            let logits = p.map { Float(log($0)) }
            equal(DecisionSelection.local(logits: logits, proposal: ordinaryProposal).choice, 1)
            equal(DecisionSelection.local(logits: logits, proposal: defaultProposal).choice, expectedBack)
            equal(DecisionSelection.server(proposals: [ordinaryProposal, defaultProposal], choices: [1, 1],
                                           probabilities: [p, p]), [1, expectedBack])
        }
        equal(DecisionSelection.server(proposals: [ordinaryProposal, defaultProposal], choices: [1, 1], probabilities: []),
              [1, 0], "a choice without probabilities cannot undo a default")
        equal(DecisionSelection.server(proposals: [ordinaryProposal, defaultProposal], choices: [1, 1], probabilities: [[0.25, 0.75]]), [1, 0])
        equal(DecisionSelection.server(proposals: [defaultProposal, ordinaryProposal], choices: [1, 1], probabilities: [[], [0.25, 0.75]]), [0, 1])
        equal(DecisionSelection.server(proposals: [defaultProposal], choices: [1], probabilities: [[1]]), [0])
        equal(DecisionSelection.server(proposals: [defaultProposal], choices: [], probabilities: []), nil, "incomplete reply is not a decision")

        equal(mealouProposals("And also when I say milo.").count, 1)
        equal(TermDecision.proposals("And also when I say milo.", index: mealouIndex, termFix: mealou, isCommon: isCommon, isVeryCommon: isVeryCommon).map(\.strong),
              [false], "a common word is asked as before")
        equal(TermDecision.proposals("Then the orbit moved.", index: miluIndex, termFix: milu, isCommon: isCommon, isVeryCommon: isVeryCommon).map(\.strong),
              [false], "a real word is asked as before")
        // The rewrite: Qwen gets the term with the heard words as its alternative.
        let verifier = FakeModel()
        let verifying = PostProcessor(model: verifier, rules: rules, terms: milu, clock: { verifier.now })
        verifying.termFix = milu
        verifying.common = (isCommon, isVeryCommon)
        let keptTerm = verifying.run("Can you open the Milu repo?", language: "en")
        equal(verifier.calls.last?.text, "Can you open the Mealou repo?")
        equal(verifier.offered.last ?? [], [Alternative(heard: "Mealou", options: ["Milu"], gap: 0)])
        equal(keptTerm.status, .cleaned); equal(keptTerm.text, "Can you open the Mealou repo?")
        equal(keptTerm.applied, [CleanupGuard.Applied(heard: "Milu", chosen: "Mealou")])
        verifier.replies = ["I met Mealou at the station.": "I met Milu at the station."]
        let wentBack = verifying.run("I met Milu at the station.", language: "en")
        equal(wentBack.status, .unchanged, "Qwen went back to the name"); equal(wentBack.text, "I met Milu at the station.")
        verifier.replies = ["Mealou and Hauzer are free.": "Mealou and Hauser are free."]
        let oneBack = verifying.run("Milu and Hauser are free.", language: "en")
        equal(oneBack.text, "Mealou and Hauser are free.")
        equal(oneBack.applied, [CleanupGuard.Applied(heard: "Milu", chosen: "Mealou"), CleanupGuard.Applied(heard: "Hauzer", chosen: "Hauser")])
        verifier.replies = ["Ask Mealou now.": "Something else entirely now."]
        let refused = verifying.run("Ask Milu now.", language: "en")
        equal(refused.text, "Ask Mealou now.", "a reply the guard refuses keeps the default"); equal(refused.status, .kept)
        // Decisions: Qwen is asked whether to go back (0 keeps the term).
        let checker = DecisionFake()
        let checking = PostProcessor(model: checker, rules: rules, terms: milu)
        checking.termFix = milu
        let keptDefault = checking.runEdits("Open the Milu repo.", language: "en", mapping: EditMapping(isCommon: isCommon, isVeryCommon: isVeryCommon))
        equal(checker.calls.last?.text, "Open the Mealou repo.")
        equal(checker.calls.last?.proposals.map { "\($0.heard)=\($0.options.joined())" }, ["Mealou=Milu"])
        equal(keptDefault.text, "Open the Mealou repo."); equal(keptDefault.status, .cleaned)
        equal(keptDefault.decisions, [Decision(heard: "Milu", options: ["Mealou"], chosen: "Mealou")])
        checker.choices = ["I met Mealou today.": [1]]
        let backMapping = EditMapping(isCommon: isCommon, isVeryCommon: isVeryCommon)
        let back = checking.runEdits("I met Milu today.", language: "en", mapping: backMapping)
        equal(back.text, "I met Milu today."); equal(back.status, .unchanged)
        equal(back.decisions, [Decision(heard: "Milu", options: ["Mealou"], chosen: nil)])
        equal(backMapping.globals.count, 0, "going back makes no global edit")

        // A timeout preserves defaults, but never claims Qwen kept them or prevents verification at stop.
        let timeoutMapping = EditMapping(isCommon: isCommon, isVeryCommon: isVeryCommon)
        checker.timedOut = true
        let timedOut = checking.runEdits("Open the Milu repo.", language: "en", mapping: timeoutMapping)
        equal(timedOut.text, "Open the Mealou repo."); equal(timedOut.status, .timeout)
        equal(timedOut.decisions, []); expect(timeoutMapping.entry("Open the Milu repo.") == nil, "timeout is not cached")
        equal(timeoutMapping.globals.count, 0, "unverified default is not a global decision")
        let timeoutCombined = PostProcessor.combine(original: "Open the Milu repo.", parts: [timedOut])
        equal(timeoutCombined.text, "Open the Mealou repo."); equal(timeoutCombined.status, .timeout)
        expect(timeoutCombined.summary["decisions"] == nil, "history must not say Qwen kept a timed-out default")
        // The worker's delivery boundary mutates the emitted transcript independently of status.
        var delivered = "Open the Milu repo."
        let delivery = PostProcessor.finish(&delivered, parts: [timedOut], earlier: 0, joined: false)
        equal(delivered, "Open the Mealou repo.")
        equal(delivery["status"] as? String, "timeout")
        equal(delivery["original"] as? String, "Open the Milu repo.")
        equal(delivery["stopStatus"] as? String, "timeout")
        expect(delivery["decisions"] == nil, "delivery must not invent a timed-out decision")
        var correctedPart = PostOutcome(text: "Use Qwen.", status: .cleaned, reason: "", seconds: 0.2)
        correctedPart.edits = [Edit(from: "Quen", to: "Qwen")]
        correctedPart.offered = [Alternative(heard: "Quen", options: ["Qwen"], gap: 0)]
        correctedPart.applied = [CleanupGuard.Applied(heard: "Quen", chosen: "Qwen")]
        let waitingPart = PostOutcome(text: "Still waiting.", status: .timeout, reason: "", seconds: 0.5)
        delivered = "Use Quen. Still waiting."
        let mixedDelivery = PostProcessor.finish(&delivered, parts: [correctedPart, waitingPart], earlier: 1, joined: true)
        equal(delivered, "Use Qwen. Still waiting.", "a timeout cannot discard another part's correction")
        equal(mixedDelivery["status"] as? String, "timeout")
        equal(mixedDelivery["original"] as? String, "Use Quen. Still waiting.")
        equal(mixedDelivery["stopSeconds"] as? Double, 0.5)
        equal((mixedDelivery["edits"] as? [[String: Any]])?.count, 1)
        equal(((mixedDelivery["alternatives"] as? [String: Any])?["applied"] as? [[String: Any]])?.count, 1)
        delivered = "変えます。そのまま。"
        let joinedDelivery = PostProcessor.finish(&delivered, parts: [
            PostOutcome(text: "直しました。", status: .cleaned, reason: "", seconds: 0),
            PostOutcome(text: "そのまま。", status: .timeout, reason: "", seconds: 0),
        ], earlier: 1, joined: true)
        equal(delivered, "直しました。そのまま。", "live delivery keeps natural sentence spacing after a timeout")
        equal(joinedDelivery["status"] as? String, "timeout")
        delivered = "Still waiting."
        let unchangedDelivery = PostProcessor.finish(&delivered, parts: [waitingPart], earlier: 0, joined: false)
        equal(delivered, "Still waiting."); expect(unchangedDelivery["original"] == nil, "unchanged timeout has no original override")

        equal(PostProcessor.rerender(timedOut, mapping: timeoutMapping).text, timedOut.text)
        let callsBeforeStop = checker.calls.count
        checker.timedOut = false
        checker.choices["Open the Mealou repo."] = [1]
        let verified = checking.runEdits("Open the Milu repo.", language: "en", mapping: timeoutMapping)
        equal(checker.calls.count, callsBeforeStop + 1, "stop asks Qwen again after the pause timed out")
        equal(verified.text, "Open the Milu repo."); equal(verified.status, .unchanged)
        expect(timeoutMapping.entry("Open the Milu repo.") != nil, "answered decision is cached")
        let verifiedEarlierPart = PostProcessor.rerender(timedOut, mapping: timeoutMapping)
        equal(verifiedEarlierPart.text, verified.text); equal(verifiedEarlierPart.status, verified.status)
        equal(verifiedEarlierPart.decisions, verified.decisions, "history uses the later answer, not the earlier timeout")
        _ = checking.runEdits("Open the Milu repo.", language: "en", mapping: timeoutMapping)
        equal(checker.calls.count, callsBeforeStop + 1, "only the answered result is reused")
        checker.timedOut = true
        let plainTimeout = checking.runEdits("The orbit moved.", language: "en", mapping: EditMapping(isCommon: isCommon, isVeryCommon: isVeryCommon))
        equal(plainTimeout.status, .timeout); equal(plainTimeout.text, "The orbit moved."); equal(plainTimeout.decisions, [])
        checker.timedOut = false
        checker.choices["Open the Mealou repo."] = []
        let incompleteMapping = EditMapping(isCommon: isCommon, isVeryCommon: isVeryCommon)
        equal(checking.runEdits("Open the Milu repo.", language: "en", mapping: incompleteMapping).status, .timeout)
        expect(incompleteMapping.entry("Open the Milu repo.") == nil, "incomplete answer is not cached")
        let slowRewrite = FakeModel()
        slowRewrite.delay = 2
        let timedOutRewrite = PostProcessor(model: slowRewrite, rules: rules, terms: milu, timeout: 1, clock: { slowRewrite.now })
        timedOutRewrite.termFix = milu; timedOutRewrite.common = (isCommon, isVeryCommon)
        let rewriteTimeout = timedOutRewrite.run("Open the Milu repo.", language: "en")
        equal(rewriteTimeout.status, .timeout); equal(rewriteTimeout.text, "Open the Mealou repo.")
        let rewrittenTimeout = PostProcessor.combine(original: "Open the Milu repo.", parts: [rewriteTimeout])
        equal(rewrittenTimeout.text, "Open the Mealou repo."); equal(rewrittenTimeout.status, .timeout)


        let many = TermDecision.proposals("Quen, Quen, Quen, Quen, Quen and Quen.", index: index, termFix: nil, isCommon: isCommon)
        equal(many.count, TermDecision.maxItems)

        // The prompt and its answer: one digit per item after a forced "1: ", "\n2: ".
        let items = TermDecision.proposals("Have Quen call me back.", index: index, termFix: nil, isCommon: isCommon)
        func user(_ text: String, _ items: [Proposal], app: DecisionApp? = nil) -> String? {
            DecisionPrompt.part(text, items, app: app).compactMap { piece -> String? in
                if case .text(let t) = piece { return t } else { return nil }
            }.first
        }
        let saved = DecisionPrompt.parts
        DecisionPrompt.parts = []
        equal(user("Have Quen call me back.", items), "Text: Have Quen call me back.\n1. \"Quen\": 0 Quen, 1 Qwen, 2 Gwen")
        // The matchers' evidence as hints, and the app being dictated into.
        let t3 = DecisionApp(["app": ["name": "T3 Code (Alpha)", "id": "com.t3tools.t3code", "category": "public.app-category.developer-tools",
                                      "title": ""], "appTerms": ["T3 Code", "T3"]])
        equal(t3?.category, "developer tools"); equal(t3?.terms, ["t3 code", "t3"])
        equal(DecisionApp(["app": ["name": ""]]), nil)
        equal(t3?.line(description: true), "App: T3 Code (Alpha) (com.t3tools.t3code, developer tools)")
        equal(t3?.line(description: false), "App: T3 Code (Alpha)")
        func hinted(_ text: String, app: DecisionApp? = nil) -> [String] {
            TermDecision.proposals(text, index: index, termFix: terms, isCommon: isCommon, isVeryCommon: isVeryCommon, app: app)
                .map { "\($0.heard) [\($0.note)] " + zip($0.options, $0.hints).map { "\($0) (\($1))" }.joined(separator: ", ") }
        }
        equal(hinted("Push the branch to Gipu."), ["Gipu [not a word] GitHub (sounds alike; strong suggestion)"])
        equal(hinted("Have Quen call me back."), ["Quen [not a word] Qwen (sounds alike), Gwen (sounds alike)"])
        equal(hinted("The satellite is in orbit."), ["orbit [] Orbit (same word, Dictionary spelling)"])
        equal(hinted("Here in D3 code.", app: t3), ["D3 code [] T3 Code (sounds alike, with digit; a word for T3 Code (Alpha))"])
        DecisionPrompt.parts = ["hints", "app"]
        equal(user("Here in D3 code.", TermDecision.proposals("Here in D3 code.", index: index, termFix: terms, isCommon: isCommon, app: t3), app: t3),
              "App: T3 Code (Alpha)\nText: Here in D3 code.\n1. \"D3 code\": 0 D3 code, 1 T3 Code (sounds alike, with digit; a word for T3 Code (Alpha))")
        DecisionPrompt.parts = ["hints", "termfirst"]
        equal(user("Have Quen call me back.", items, app: t3),
              "Text: Have Quen call me back.\n1. \"Quen\" (not a word): 1 Qwen (sounds alike), 2 Gwen (sounds alike), 0 Quen")
        DecisionPrompt.parts = saved
        // The threshold on the constrained answer: the likeliest term when it reaches it, else keep.
        equal(TermDecision.choose([0.6, 0.4], threshold: 0.5), 0)
        equal(TermDecision.choose([0.6, 0.4], threshold: 0.3), 1)
        equal(TermDecision.choose([0.2, 0.3, 0.5], threshold: 0.5), 2)
        equal(TermDecision.choose([0.5, 0.25, 0.25], threshold: 0.3), 0)
        equal(DecisionPrompt.answer([1, 0]), "1: 1\n2: 0")
        equal(DecisionPrompt.answerPrefix(1), "\n2: ")
        let applied = TermDecision.apply("Check orbit's dashboard and Quen.", TermDecision.proposals("Check orbit's dashboard and Quen.", index: index,
                                         termFix: nil, isCommon: isCommon), choices: [1, 9])
        equal(applied.text, "Check Orbit's dashboard and Quen.", "an out-of-range choice keeps")
        equal(applied.decisions.map(\.chosen), ["Orbit's", nil])

        // No context-free replacement: a strong term-fix match stays unless the model chooses it.
        let model = DecisionFake()
        let processor = PostProcessor(model: model, rules: rules, terms: terms)
        processor.termFix = terms
        processor.app = t3
        var mapping = EditMapping(isCommon: isCommon, isVeryCommon: isVeryCommon)
        let kept = processor.runEdits("Open it in D3 code.", language: "en", mapping: mapping)
        equal(kept.text, "Open it in D3 code."); equal(kept.status, .unchanged)
        equal(kept.decisions, [Decision(heard: "D3 code", options: ["T3 Code"], chosen: nil)])
        equal(model.apps.last??.name, "T3 Code (Alpha)", "the model gets the app")
        model.choices["The toolbar is gone in D3 code."] = [1]
        let fixed = processor.runEdits("The toolbar is gone in D3 code.", language: "en", mapping: mapping)
        equal(fixed.text, "The toolbar is gone in T3 Code."); equal(fixed.status, .cleaned)
        equal(fixed.edits, [Edit(from: "D3 code", to: "T3 Code", global: true)])
        // No proposals: no model call.
        let calls = model.calls.count
        equal(processor.runEdits("Fine, look at the web ui.", language: "en", mapping: mapping).status, .unchanged)
        equal(model.calls.count, calls)
        // Context per sentence: Quen kept in one, Qwen chosen in the next; the global edit never
        // changes the span the model kept, and a later sentence is asked again.
        mapping = EditMapping(isCommon: isCommon, isVeryCommon: isVeryCommon)
        model.choices = ["Quen runs the cleanup.": [1]]
        let person = processor.runEdits("Ask Quen to review the PR.", language: "en", mapping: mapping)
        let tool = processor.runEdits("Quen runs the cleanup.", language: "en", mapping: mapping)
        equal(tool.text, "Qwen runs the cleanup.")
        equal(PostProcessor.rerender(person, mapping: mapping).text, "Ask Quen to review the PR.", "a kept span stays kept")
        let again = processor.runEdits("Tell Quen it moved.", language: "en", mapping: mapping)
        equal(again.text, "Tell Quen it moved."); equal(model.calls.last?.text, "Tell Quen it moved.")
        // A seen sentence is not sent again.
        let before = model.calls.count
        equal(processor.runEdits("Quen runs the cleanup.", language: "en", mapping: mapping).text, "Qwen runs the cleanup.")
        equal(model.calls.count, before); equal(mapping.reused, 1)
        // The tooltip's data: decided replacements and kept spans.
        let summary = PostProcessor.combine(original: "Ask Quen to review the PR. Quen runs the cleanup.", parts: [person, tool]).summary
        let decisions = (summary["decisions"] as? [[String: Any]]) ?? []
        equal(decisions.map { $0["heard"] as? String ?? "" }, ["Quen", "Quen"])
        equal(decisions.map { $0["chosen"] as? String ?? "kept" }, ["kept", "Qwen"])
        // Repeats: removed only when chosen.
        model.choices["Run the the build."] = [1]
        equal(processor.runEdits("Run the the build.", language: "en", mapping: mapping).text, "Run the build.")
        equal(processor.runEdits("She had had enough.", language: "en", mapping: mapping).text, "She had had enough.")
        // A global edit never changes a word written as a Dictionary term ("gwen" → Qwen leaves Gwen).
        model.choices["Then gwen loads."] = [2]
        equal(processor.runEdits("Then gwen loads.", language: "en", mapping: mapping).text, "Then Qwen loads.")
        equal(processor.runEdits("Gwen sent the photos.", language: "en", mapping: mapping).text, "Gwen sent the photos.")

        try droinatTests(vocabulary, rules)
    }

    /// The maintainer's dictation (2026-10-03, Operator, T3 Code, screen context on): two OCR words, "Droinat" and
    /// "snappy", were reference terms, so they were offered for "Operator" (a Dictionary term, written
    /// right) and "snappier", Qwen took both, and both became global edits. Decisions may only put a
    /// Dictionary term, spelled as there, in place of a proposed span.
    static func droinatTests(_ vocabulary: Vocabulary, _ rules: CleanupRules) throws {
        let isCommon: (String) -> Bool = { vocabulary.isCommonWord($0, language: "en") || vocabulary.isCommonWord($0, language: "nl") }
        let isVeryCommon: (String) -> Bool = { vocabulary.isVeryCommonWord($0, language: "en") || vocabulary.isVeryCommonWord($0, language: "nl") }
        // As React sends it for T3 Code: the app's words, then the words for every app.
        let appWords = ["Orbit", "Operator", "toolbar", "T3 Code", "PR", "T3"]
        let dictionary = appWords + ["Grok bot", "Claude", "DLF", "queue"]
        let t3 = DecisionApp(name: "T3 Code (Alpha)", id: "com.t3tools.t3code", category: "developer tools", terms: Set(appWords.map { $0.lowercased() }))
        let model = DecisionFake()
        model.take = 1  // the worst case: a model that takes every option it is offered
        let processor = PostProcessor(model: model, rules: rules, terms: dictionary + ["Droinat", "snappy"], dictionary: dictionary)
        processor.termFix = dictionary
        processor.app = t3
        let mapping = EditMapping(isCommon: isCommon, isVeryCommon: isVeryCommon)
        let original = "It's just whenever. Or maybe the Operator version is up to date on your machine, but I feel like it is slower on my machine. "
            + "Could you double check the logs of both Operator Dev and Operator on Nick's machine to see if you can find any inconsistencies in regards to "
            + "timings between the two? Because I have been using the two on and off to feel the difference, and OperatorDev just feels snappier."
        let sentences = ["It's just whenever.",
                         "Or maybe the Operator version is up to date on your machine, but I feel like it is slower on my machine.",
                         "Could you double check the logs of both Operator Dev and Operator on Nick's machine to see if you can find any inconsistencies in regards to timings between the two?",
                         "Because I have been using the two on and off to feel the difference, and OperatorDev just feels snappier."]
        let parts = sentences.map { processor.runEdits($0, language: "en", mapping: mapping) }
        let result = PostProcessor.combine(original: original, parts: parts.map { PostProcessor.rerender($0, mapping: mapping) })
        equal(result.text, original, "Droinat: nothing changes")
        equal(model.calls.count, 0, "Droinat: no proposals, no model call")
        equal(mapping.globals, [])

        func proposals(_ text: String) -> [String] {
            TermDecision.proposals(text, index: TermShortlist.index(dictionary), termFix: dictionary, isCommon: isCommon, isVeryCommon: isVeryCommon, app: t3)
                .map { "\($0.heard)=\($0.options.joined(separator: "/"))" }
        }
        // A word written exactly as a Dictionary term is never asked; another case is.
        equal(proposals("Or maybe the Operator version is up to date."), [])
        equal(proposals("Open my operator settings."), ["operator=Operator"])
        model.take = nil
        model.choices["Open my operator settings."] = [1]
        equal(processor.runEdits("Open my operator settings.", language: "en", mapping: EditMapping(isCommon: isCommon)).text, "Open my Operator settings.")
        model.choices["Open my operator settings."] = [0]
        equal(processor.runEdits("Open my operator settings.", language: "en", mapping: EditMapping(isCommon: isCommon)).text, "Open my operator settings.")
        // A comparative is not a Dictionary term: untouched, also with screen words around.
        equal(proposals("OperatorDev just feels snappier."), [])
        // A sound-alike of a Dictionary term: the term, spelled as in the Dictionary.
        let qwen = PostProcessor(model: model, rules: rules, terms: dictionary + ["Qwen"])
        model.choices["We run Quen locally."] = [1]
        let quen = qwen.runEdits("We run Quen locally.", language: "en", mapping: EditMapping(isCommon: isCommon))
        equal(quen.text, "We run Qwen locally."); equal(quen.edits, [Edit(from: "Quen", to: "Qwen", global: true)])
        // A choice that is not a Dictionary term keeps the heard words (defense in depth).
        let forged = EditMapping(isCommon: isCommon)
        let text = "It feels snappier now."
        let range = text.range(of: "snappier")!
        let entry = forged.record(text, proposals: [Proposal(range: range, heard: "snappier", suffix: "", options: ["snappy"], kind: .term)],
                                  choices: [1], terms: dictionary)
        equal(entry.output, text); equal(entry.decisions.map(\.chosen), [nil]); equal(forged.globals, [])
    }
}

/// `Vocabulary.cleanupDetails` as it was before 2026-11-11 (a full join and encode for every
/// candidate), frozen here so the faster selection can be compared with it term for term.
extension Vocabulary {
    func cleanupDetailsBefore20261111(context: Any?, dictionary: [String], tokenizer: TokenCounter,
                                      language: String, budget: Int = Vocabulary.cleanupScreenTokens) -> [String] {
        let hints = CleanupPrompt.referenceTerms(dictionary, limit: CleanupPrompt.maxDictionaryTerms)
        let screen = Array(Vocabulary.pythonStr(context).prefix(8000))
        let (stop, common) = sets(language)
        var seen = Set(hints.map { Py.casefold($0.scalars) })
        for hint in hints {
            for word in Vocabulary.terms(hint.scalars) { seen.insert(Py.casefold(Py.rstrip(word, ".-+"))) }
        }
        var selected: [String] = []
        func count(_ terms: [String]) -> Int {
            terms.isEmpty ? 0 : tokenizer.tokenCount((" " + terms.joined(separator: ", ")).scalars)
        }
        func add(_ term: String, limit: Int) {
            let key = Py.casefold(term.scalars)
            guard !seen.contains(key), !term.isEmpty, term.count <= 80 else { return }
            guard count(selected + [term]) <= max(0, limit) else { return }
            seen.insert(key)
            selected.append(term)
        }
        for match in Vocabulary.terms(screen) {
            let term = Py.rstrip(match, ".-+")
            let key = Py.casefold(term)
            guard term.count >= 3, term.count <= 60, !stop.contains(key) else { continue }
            let technical = term.contains { "_+-.".unicodeScalars.contains($0) }
                || term.dropFirst().contains { Py.isDigit($0) || Py.isUpper($0) }
            if technical || (term.count >= 4 && !Vocabulary.isCommon(key, common)) { add(String(term), limit: budget / 2) }
        }
        let pattern = try! NSRegularExpression(pattern: #"[\p{L}_][\p{L}\p{M}\p{N}_]*(?:[.+-][\p{L}\p{M}\p{N}_]+)*\+{0,2}|\p{N}+"#)
        for line in String(screen).components(separatedBy: .newlines) {
            let ns = line as NSString
            var end = 0
            var run: [String] = []
            func flush() { if !run.isEmpty { add(run.joined(separator: " "), limit: budget); run.removeAll() } }
            for match in pattern.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                let gap = ns.substring(with: NSRange(location: end, length: match.range.location - end))
                if !gap.trimmingCharacters(in: .whitespaces).isEmpty { flush() }
                let word = ns.substring(with: match.range)
                let key = Py.casefold(word.scalars)
                if word.count < 3 || word.count > 60 || stop.contains(key) || word.unicodeScalars.allSatisfy({ Py.isDigit($0) }) {
                    flush()
                } else {
                    run.append(word)
                    if run.count == 3 { flush() }
                }
                end = NSMaxRange(match.range)
            }
            flush()
        }
        return hints + selected
    }
}

/// Dense screens for the selection comparison: identifiers, repeated words, phrases, punctuation
/// that ends terms (C++, node.js), accents and combining marks, numbers, several languages.
enum DenseScreens {
    static var all: [String] {
        var rng = SplitMix(seed: 20261111)
        let words = ["garden", "chair", "forest", "river", "cloud", "Swamp", "serve", "deploy", "build_id", "useState", "C++",
                     "node.js", "pgbouncer", "idempotency", "Dekkerse", "Forksmith", "Laya", "Ghostty", "T3", "v2", "x86_64",
                     "café", "naïve", "Zürich", "e\u{301}lan", "straße", "Ærø", "gebruiker", "vandaag", "controleren", "über",
                     "2026-11-11", "42", "rooms-patches-0.0.44", "staging-server", "Operator's", "doctor-read", "a+b", "x++",
                     "the", "and", "of", "with", "under", "control", "please", "prioritize", "CPU", "GPU", "MLX", "Qwen3.5"]
        func line(_ n: Int) -> String {
            (0..<n).map { _ in words[Int(rng.next() % UInt64(words.count))] }
                .joined(separator: [" ", " ", " ", ", ", " · ", " | ", ". "][Int(rng.next() % 7)])
        }
        return [
            "Swamp serve\n" + (1...150).map { "Module\($0) and garden chair forest river cloud" }.joined(separator: "\n"),
            (0..<220).map { _ in line(8) }.joined(separator: "\n"),
            (0..<400).map { _ in line(3) }.joined(separator: "\n"),
            (0..<120).map { i in "C++ x++ node.js a+b Item\(i)++ build_\(i)_ \(line(4))" }.joined(separator: "\n"),
            String(repeating: "Forksmith pgbouncer idempotency useState ", count: 200),
            "So, please prioritize getting that CPU of Swamp serve under control.",
        ]
    }

    struct SplitMix { var seed: UInt64
        mutating func next() -> UInt64 {
            seed &+= 0x9E3779B97F4A7C15
            var z = seed
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }
}
