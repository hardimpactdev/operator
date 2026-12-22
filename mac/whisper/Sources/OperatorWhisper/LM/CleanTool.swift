import CryptoKit
import Foundation
import MLX

/// `operator-stt clean`: see main.swift.
enum CleanTool {
    static func run(data: URL, key: String) -> Int32 {
        if ProcessInfo.processInfo.environment["OPERATOR_PROFANITY_FILTER"] == "1" {
            _ = Cleaner.useRewrite(true)
            _ = Cleaner.useProfanityFilter(true)
        }
        let out = ProtocolOutput()
        guard let choice = try? Cleaner.choice(key), let dir = choice.repo.completeSnapshot(data: data) else {
            out.emit("error", ["message": "\(key) is not cached in \(data.path)"])
            return 1
        }
        Memory.cacheLimit = Worker.cacheLimit
        let wiredBudget = WiredBudget()
        defer { wiredBudget.update(needed: false) }
        let resources = URL(fileURLWithPath: ProcessInfo.processInfo.environment["OPERATOR_SPEECH_RESOURCES"]
                                ?? executableDirectory().appendingPathComponent("../../whisper/Resources").standardized.path)
        if let address = ProcessInfo.processInfo.environment["OPERATOR_SERVER"] {
            return runOnServer(address: address, dir: dir, resources: resources, out: out)
        }
        do {
            let rules = try CleanupRules(contentsOf: resources.appendingPathComponent("cleanup_rules.json"))
            // Prompt experiments: another system prompt (the fixed prefix is built at load). Not used by
            // the app; measured on 2026-10-01.
            if let system = ProcessInfo.processInfo.environment["OPERATOR_CLEANUP_SYSTEM"] { CleanupPrompt.system = system }
            let started = ProcessInfo.processInfo.systemUptime
            // OPERATOR_CLEANUP_BACKEND=metal: the Metal engine, with no fallback (a measurement must not change engine).
            let metal = CleanupBackend.requested(nil) == .metal
            let cleaner: any LocalCleaner = metal ? try MetalCleaner(choice: choice, directory: dir)
                                                  : try withError { try Cleaner(choice: choice, directory: dir) }
            wiredBudget.update(needed: !metal)
            let speculative = cleaner.speculative
            out.emit("loaded", ["model": choice.key, "seconds": ProcessInfo.processInfo.systemUptime - started, "speculative": speculative,
                                "cleanupBackend": (metal ? CleanupBackend.metal : .mlx).rawValue, "footprint": footprint(),
                                "activeMemory": Memory.activeMemory, "peakMemory": Memory.peakMemory])
            Memory.clearCache()
            var mapping = EditMapping()
            var mappingName = ""
            let vocabulary = try Vocabulary(vendor: resources.appendingPathComponent("vendor"))
            func isCommon(_ language: String) -> (String) -> Bool {
                language == "auto"
                    ? { vocabulary.isCommonWord($0, language: "en") || vocabulary.isCommonWord($0, language: "nl") }
                    : { vocabulary.isCommonWord($0, language: language) }
            }
            func isVeryCommon(_ language: String) -> (String) -> Bool {
                language == "auto"
                    ? { vocabulary.isVeryCommonWord($0, language: "en") || vocabulary.isVeryCommonWord($0, language: "nl") }
                    : { vocabulary.isVeryCommonWord($0, language: language) }
            }
            while let line = readLine(strippingNewline: true) {
                guard let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                // The layout pass on this Mac (with OPERATOR_QWEN_EDITS=off): as `runOnServer`'s `sentences`.
                if let sentences = request["sentences"] as? [String] {
                    out.emit("laidOut", laidOut(sentences, LayoutPass(prompt: cleaner.prompt, client: nil, local: { cleaner })))
                    continue
                }
                // Checks: the model's reply to one rewrite prompt without the post-processor ("raw", with
                // "reference"), as a digest unless "echo" asks for the text. "interruptAfter": n ends the
                // call at the n-th time it asks. "prepare" prefills a reference line; "endDictation" forgets it;
                // "warm" is the worker's warm-up pass.
                if let reference = request["prepare"] as? String {
                    out.emit("prepared", ["prefilled": cleaner.prepare(reference)])
                    continue
                }
                if request["endDictation"] as? Bool == true { cleaner.endDictation(); out.emit("ended"); continue }
                if request["warm"] as? Bool == true { cleaner.warm(); out.emit("warmed"); continue }
                if let raw = request["raw"] as? String {
                    cleaner.speculative = request["speculative"] as? Bool ?? speculative
                    if var left = (request["interruptAfter"] as? NSNumber)?.intValue {
                        CleanupInterrupt.check = { left -= 1; return left < 0 }
                    }
                    let reply = cleaner.complete(raw, reference: request["reference"] as? String ?? "", before: request["before"] as? String ?? "",
                                                 alternatives: [], deadline: .infinity)
                    CleanupInterrupt.check = nil
                    var fields: [String: Any] = [
                        "digest": reply.map { SHA256.hash(data: Data($0.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() } as Any? ?? NSNull(),
                        "promptTokens": cleaner.last.promptTokens, "newTokens": cleaner.last.newTokens, "modelSeconds": cleaner.last.seconds,
                        "prefillSeconds": cleaner.last.prefillSeconds, "passes": cleaner.last.passes, "drafted": cleaner.last.drafted,
                        "accepted": cleaner.last.accepted, "footprint": footprint()]
                    if request["echo"] as? Bool == true { fields["reply"] = reply as Any? ?? NSNull() }
                    out.emit("completed", fields)
                    Memory.clearCache()
                    continue
                }
                guard let text = request["text"] as? String else { continue }
                let terms = request["terms"] as? [String] ?? []
                let language = request["language"] as? String ?? "en"
                let timeout = (request["timeout"] as? NSNumber)?.doubleValue ?? PostProcessor.timeout
                // Comparisons: "speculative": false decodes one token per step; "lengths" sets the drafts.
                cleaner.speculative = request["speculative"] as? Bool ?? speculative
                cleaner.draftLengths = request["lengths"] as? [Int] ?? cleaner.defaultDraftLengths
                let recorder = Recorder(cleaner)
                // "dictionary": the Dictionary words among "terms" (the rest are screen words); default all.
                let processor = PostProcessor(model: recorder, rules: rules, terms: terms, dictionary: request["dictionary"] as? [String], timeout: timeout)
                // Decisions: "termFix": true adds the term fix's proposals for `terms` (or "dictionary").
                if request["termFix"] as? Bool == true { processor.termFix = request["dictionary"] as? [String] ?? terms }
                processor.common = (isCommon(language), isVeryCommon(language))
                processor.app = DecisionApp(request)
                processor.notes = TermNotes.parse(request["dictionaryDetails"], dictionary: request["dictionary"] as? [String] ?? terms)
                // Whisper's alternatives: [{"heard", "options", "gap"}]; "unsureLabel" tries another wording.
                let alternatives = (request["alternatives"] as? [[String: Any]] ?? []).compactMap { a -> Alternative? in
                    guard let heard = a["heard"] as? String, let options = a["options"] as? [String] else { return nil }
                    return Alternative(heard: heard, options: options, gap: (a["gap"] as? NSNumber)?.doubleValue ?? 0)
                }
                if let label = request["unsureLabel"] as? String { CleanupPrompt.unsureLabel = label }
                // Edits mode: "mapping" names a dictation whose edits carry over between lines (global edits).
                var mappingKey: String?
                if cleaner.answersWithEdits, let key = request["mapping"] as? String {
                    if key != mappingName { mapping = EditMapping(isCommon: isCommon(language), isVeryCommon: isVeryCommon(language)); mappingName = key }
                    mappingKey = key
                }
                // Checks: "interruptAfter": n ends this line's model calls at the n-th time they ask.
                if var left = (request["interruptAfter"] as? NSNumber)?.intValue {
                    CleanupInterrupt.check = { left -= 1; return left < 0 }
                }
                defer { CleanupInterrupt.check = nil }
                let outcome = cleaner.answersWithEdits
                    ? processor.runEdits(text, language: language, before: request["before"] as? String ?? "",
                                         mapping: mappingKey == nil ? EditMapping(isCommon: isCommon(language), isVeryCommon: isVeryCommon(language)) : mapping)
                    : processor.run(text, language: language, before: request["before"] as? String ?? "", alternatives: alternatives)
                if request["keepDictation"] as? Bool != true { cleaner.endDictation() }
                out.emit("cleaned", ["text": outcome.text, "status": outcome.status.rawValue, "reason": outcome.reason,
                                     "offered": outcome.offered.count,
                                     "applied": outcome.applied.map { ["heard": $0.heard, "chosen": $0.chosen] },
                                     "seconds": outcome.seconds, "reply": recorder.reply ?? NSNull(),
                                     "promptTokens": cleaner.last.promptTokens, "newTokens": cleaner.last.newTokens,
                                     "modelSeconds": cleaner.last.seconds, "prefillSeconds": cleaner.last.prefillSeconds, "passes": cleaner.last.passes,
                                     "drafted": cleaner.last.drafted, "accepted": cleaner.last.accepted, "trace": cleaner.last.trace,
                                     "peakMemory": Memory.peakMemory, "activeMemory": Memory.activeMemory]
                    .merging(editFields(outcome)) { $1 }.merging(decisionFields(outcome, cleaner)) { $1 })
                Memory.clearCache()
            }
            return 0
        } catch {
            out.emit("error", ["message": "\(error)"])
            return 1
        }
    }

    /// `OPERATOR_SERVER=<host:port> OPERATOR_SERVER_TOKEN=<token> [OPERATOR_DECISION_MODEL=<key>]`: Dictionary
    /// decisions on an Operator server (server/README.md) with the same prompts, proposals and threshold,
    /// or with `OPERATOR_QWEN_EDITS=off` the rewrite (each answer then has the GPU's seconds and the
    /// reply's tokens); only Qwen's tokenizer loads here. Lines as above ("text", "terms"/"dictionary", "termFix",
    /// "app", "before", "language"); each answer has the decisions, probabilities and seconds.
    static func runOnServer(address: String, dir: URL, resources: URL, out: ProtocolOutput) -> Int32 {
        do {
            let rules = try CleanupRules(contentsOf: resources.appendingPathComponent("cleanup_rules.json"))
            let vocabulary = try Vocabulary(vendor: resources.appendingPathComponent("vendor"))
            let prompt = try PromptTokens(directory: dir, profanityFilter: Cleaner.profanityFilterDefault)
            let client = ServerClient(sessions: SessionAudio())
            let env = ProcessInfo.processInfo.environment
            guard let endpoint = ServerClient.address(address) else { return 1 }
            client.configure(.init(address: endpoint, token: env["OPERATOR_SERVER_TOKEN"] ?? ""))
            Thread.sleep(forTimeInterval: 0.05)
            guard client.waitForOutcome(10) else {
                out.emit("error", ["message": "the Operator server at \(address) did not answer"])
                return 1
            }
            var failures: [String] = []
            let server = ServerCleaner(prompt: prompt, client: client, local: { nil }, record: { _, failure in if let failure { failures.append(failure) } })
            server.model = env["OPERATOR_DECISION_MODEL"]
            out.emit("loaded", ["model": server.model ?? "server default", "server": client.name ?? address])
            while let line = readLine(strippingNewline: true) {
                guard let request = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                // Operator Dev's layout pass (Text/Layout.swift): `sentences` laid out one call each, as the
                // live window finishes them; the answer has the laid-out text and each step.
                if let sentences = request["sentences"] as? [String] {
                    let pass = LayoutPass(prompt: prompt, client: client)
                    pass.model = server.model
                    out.emit("laidOut", laidOut(sentences, pass))
                    continue
                }
                guard let text = request["text"] as? String else { continue }
                let terms = request["terms"] as? [String] ?? []
                let language = request["language"] as? String ?? "en"
                let recorder = Recorder(server)
                let processor = PostProcessor(model: recorder, rules: rules, terms: terms, dictionary: request["dictionary"] as? [String])
                if request["termFix"] as? Bool == true { processor.termFix = request["dictionary"] as? [String] ?? terms }
                processor.common = ({ vocabulary.isCommonWord($0, language: language) }, { vocabulary.isVeryCommonWord($0, language: language) })
                processor.app = DecisionApp(request)
                failures = []
                server.lastRewrite = nil
                let outcome = Cleaner.editsDefault
                    ? processor.runEdits(text, language: language, before: request["before"] as? String ?? "",
                                         mapping: EditMapping(isCommon: { vocabulary.isCommonWord($0, language: language) },
                                                              isVeryCommon: { vocabulary.isVeryCommonWord($0, language: language) }))
                    : processor.run(text, language: language, before: request["before"] as? String ?? "")
                out.emit("cleaned", ["text": outcome.text, "status": outcome.status.rawValue, "reason": outcome.reason, "seconds": outcome.seconds,
                                     "reply": recorder.reply ?? NSNull(), "decisions": outcome.decisions.map(\.json),
                                     "probabilities": outcome.decisions.isEmpty ? [] : server.lastProbabilities,
                                     "gpuSeconds": server.lastRewrite?.seconds ?? NSNull(), "newTokens": server.lastRewrite?.tokens ?? NSNull(),
                                     "failures": failures].merging(editFields(outcome)) { $1 })
            }
            return 0
        } catch {
            out.emit("error", ["message": "\(error)"])
            return 1
        }
    }

    /// `sentences` laid out one call each, as the live window finishes them: the text and each step.
    static func laidOut(_ sentences: [String], _ pass: LayoutPass) -> [String: Any] {
        var state = LayoutState()
        var steps: [[String: Any]] = []
        for sentence in sentences {
            let rejected = state.rejected
            pass.lay(&state, new: sentence)
            steps.append(["frozen": state.frozen, "open": state.open, "rejected": state.rejected > rejected])
        }
        return ["text": state.text, "calls": state.calls, "seconds": state.seconds, "rejected": state.rejected, "steps": steps]
    }

    static func editFields(_ outcome: PostOutcome) -> [String: Any] {
        if let input = outcome.input { return ["input": input, "edits": outcome.edits.map(\.json), "shortlist": outcome.shortlist] }
        return [:]
    }

    /// The process's physical footprint in bytes (the Metal engine's memory is not MLX's).
    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }

    static func decisionFields(_ outcome: PostOutcome, _ cleaner: any LocalCleaner) -> [String: Any] {
        if cleaner.decides {
            return ["decisions": outcome.decisions.map(\.json), "probabilities": outcome.decisions.isEmpty ? [] : cleaner.lastProbabilities]
        }
        return [:]
    }

    /// Passes calls through and keeps the raw reply.
    final class Recorder: CleanupModel {
        let inner: CleanupModel
        var reply: String?
        init(_ inner: CleanupModel) { self.inner = inner }
        var languages: Set<String> { inner.languages }
        var answersWithEdits: Bool { inner.answersWithEdits }
        var filtersProfanity: Bool { inner.filtersProfanity }
        var decides: Bool { inner.decides }
        var decidesVariants: Bool { inner.decidesVariants }
        func decide(_ text: String, proposals: [Proposal], app: DecisionApp?, before: String) -> [Int]? {
            let choices = inner.decide(text, proposals: proposals, app: app, before: before)
            reply = choices.map { DecisionPrompt.answer($0) }
            return choices
        }
        func complete(_ text: String, reference: String, before: String, alternatives: [Alternative], deadline: TimeInterval) -> String? {
            reply = inner.complete(text, reference: reference, before: before, alternatives: alternatives, deadline: deadline)
            return reply
        }
    }
}
