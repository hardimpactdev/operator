// Checks for the Metal engine for Gemma 4 E4B (whisper/Sources/Gemma4Metal). Part of scripts/test-whisper.sh;
// needs no MLX. Compiled with the engine's sources against the CohereMetal module (its safetensors reader).
//
//   gemma4-metal-checks [<model folder> <gemma-kernels.metallib>]
//
// 1. Always: a config that is not Gemma 4 E4B 4-bit, missing kernels and missing files throw. Nothing traps.
// 2. With the cached mlx-community/gemma-4-e4b-it-4bit snapshot and the built kernels: the engine on the GPU.
//    Corrupt weights, bad inputs, drafted rows against one-token steps, saved prefixes, interrupted and
//    failed passes followed by an exact pass, more than 2,048 positions, the position limit, and digit
//    scores. Token ids are synthetic. Prints counts only. Run it alone on the GPU.
//
// The cleaner on top of the engine (rewrite, decisions, layout, reference line) is checked through the
// worker: whisper/scripts/gemma4_metal_check.py.
import CohereMetal
import Foundation
import Metal

@main
struct Gemma4MetalChecks {
    nonisolated(unsafe) static var checks = 0, failures = 0

    static func check(_ ok: Bool, _ what: @autoclosure () -> String) {
        checks += 1
        if !ok { failures += 1; print("FAIL \(what())") }
    }

    static func throwsError<E: Error>(_ type: E.Type, _ what: String, _ body: () throws -> Void) {
        do { try body(); check(false, "\(what): no error") } catch is E { check(true, what) } catch { check(false, "\(what): \(error)") }
    }

    static let good: [String: Any] = [
        "model_type": "gemma4",
        "quantization": ["group_size": 64, "bits": 4, "mode": "affine"],
        "text_config": [
            "hidden_size": 2560, "num_hidden_layers": 42, "intermediate_size": 10240, "num_attention_heads": 8,
            "num_key_value_heads": 2, "head_dim": 256, "global_head_dim": 512, "vocab_size": 262144,
            "vocab_size_per_layer_input": 262144, "hidden_size_per_layer_input": 256, "num_kv_shared_layers": 18,
            "sliding_window": 512, "rms_norm_eps": 1e-6, "final_logit_softcapping": 30.0, "use_double_wide_mlp": false,
            "tie_word_embeddings": true,
            "layer_types": (0..<42).map { $0 % 6 == 5 ? "full_attention" : "sliding_attention" },
            "rope_parameters": ["full_attention": ["partial_rotary_factor": 0.25, "rope_theta": 1_000_000.0, "rope_type": "proportional"],
                                "sliding_attention": ["rope_theta": 10000.0, "rope_type": "default"]],
        ] as [String: Any],
    ]

    /// A folder with this config.json (and nothing else).
    static func folder(_ config: Any?) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gemma-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        if let text = config as? String {
            try Data(text.utf8).write(to: url.appendingPathComponent("config.json"))
        } else if let config {
            try JSONSerialization.data(withJSONObject: config).write(to: url.appendingPathComponent("config.json"))
        }
        return url
    }

    static func changed(_ path: [String], _ value: Any) -> [String: Any] {
        var config = good
        if path.count == 1 {
            config[path[0]] = value
        } else {
            var inner = config[path[0]] as? [String: Any] ?? [:]
            inner[path[1]] = value
            config[path[0]] = inner
        }
        return config
    }

    static func configs() throws {
        var made: [URL] = []
        defer { for url in made { try? FileManager.default.removeItem(at: url) } }
        func at(_ config: Any?) throws -> URL {
            let url = try folder(config)
            made.append(url)
            return url
        }
        let valid = try at(good)
        do { try checkConfig(valid); check(true, "the E4B config") } catch { check(false, "the E4B config: \(error)") }
        throwsError(EngineError.self, "no config.json") { try checkConfig(try at(nil)) }
        throwsError(EngineError.self, "a config that is not JSON") { try checkConfig(try at("{ not json")) }
        throwsError(EngineError.self, "a config that is an array") { try checkConfig(try at("[1, 2]")) }
        // E2B, other quantizations and other shapes: the worker falls back to MLX for each.
        let others: [([String], Any, String)] = [
            (["model_type"], "qwen3", "another model type"), (["text_config", "hidden_size"], 1536, "E2B's width"),
            (["text_config", "num_hidden_layers"], 35, "E2B's depth"), (["text_config", "intermediate_size"], 6144, "another MLP width"),
            (["text_config", "num_key_value_heads"], 1, "one KV head"), (["text_config", "global_head_dim"], 256, "another global head"),
            (["text_config", "vocab_size"], 262145, "another vocabulary"), (["text_config", "num_kv_shared_layers"], 20, "other shared layers"),
            (["text_config", "sliding_window"], 1024, "another window"), (["text_config", "final_logit_softcapping"], NSNull(), "no softcap"),
            (["text_config", "use_double_wide_mlp"], true, "a double-wide MLP"), (["text_config", "tie_word_embeddings"], false, "untied embeddings"),
            (["text_config", "layer_types"], ["sliding_attention"], "other layer types"), (["text_config", "hidden_size"], "wide", "a width that is text"),
            (["quantization", "bits"], 8, "8-bit weights"), (["quantization", "group_size"], 32, "groups of 32"),
            (["quantization", "mode"], "mxfp4", "another quantization mode"), (["quantization"], "none", "no quantization"),
        ]
        for (path, value, what) in others {
            throwsError(EngineError.self, what) { try checkConfig(try at(changed(path, value))) }
        }
        // The engine checks the config, then the kernels, before it touches the weights.
        let absent = valid.appendingPathComponent("absent.metallib")
        throwsError(EngineError.self, "no kernels") { _ = try GemmaEngine(folder: valid, metallib: absent) }
        throwsError(EngineError.self, "E2B with no kernels") {
            _ = try GemmaEngine(folder: try at(changed(["text_config", "hidden_size"], 1536)), metallib: absent)
        }
        // Optional draft rows never take the room the reply needs at the position limit.
        check(GemmaEngine.draftRoom(23, position: 400, rows: 40) == 23, "a draft far from the limit is whole")
        check(GemmaEngine.draftRoom(23, position: GemmaEngine.maxPositions - 50, rows: 40) == 10, "a draft near the limit shrinks to the room left")
        check(GemmaEngine.draftRoom(23, position: GemmaEngine.maxPositions - 40, rows: 40) == 0, "no draft when the rows fill the cache")
        check(GemmaEngine.draftRoom(23, position: GemmaEngine.maxPositions - 10, rows: 40) == 0, "no draft when the rows do not fit")
        check(GemmaEngine.draftRoom(7, position: 100, rows: 1, limit: 104) == 3, "a draft before one more row")
        let junk = valid.appendingPathComponent("junk.metallib")
        try Data(count: 4096).write(to: junk)
        do { _ = try GemmaEngine(folder: valid, metallib: junk); check(false, "kernels that are not a library: no error") } catch { check(true, "kernels that are not a library") }
    }

    // MARK: GPU

    static func gpu(_ model: URL, _ metallib: URL) throws {
        // Weights that are missing, cut short or of another shape throw after the kernels loaded.
        let broken = try folder(nil)
        defer { try? FileManager.default.removeItem(at: broken) }
        try FileManager.default.copyItem(at: model.appendingPathComponent("config.json"), to: broken.appendingPathComponent("config.json"))
        throwsError(EngineError.self, "no model.safetensors") { _ = try GemmaEngine(folder: broken, metallib: metallib) }
        let weights = broken.appendingPathComponent("model.safetensors")
        try Data(count: 3).write(to: weights)
        throwsError(EngineError.self, "weights of 3 bytes") { _ = try GemmaEngine(folder: broken, metallib: metallib) }
        let header = #"{"language_model.model.embed_tokens.weight":{"dtype":"U32","shape":[2,4],"data_offsets":[0,32]}}"#
        var bytes = Data()
        withUnsafeBytes(of: UInt64(header.utf8.count).littleEndian) { bytes.append(contentsOf: $0) }
        bytes.append(Data(header.utf8))
        bytes.append(Data(count: 32))
        try bytes.write(to: weights)
        throwsError(EngineError.self, "weights of another shape") { _ = try GemmaEngine(folder: broken, metallib: metallib) }

        // A small cache at first, so the checks below cross its size more than once.
        let engine = try GemmaEngine(folder: model, metallib: metallib, positions: 256)
        // Deterministic synthetic ids, well inside the vocabulary.
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func ids(_ count: Int) -> [Int] {
            (0..<count).map { _ in
                state = state &* 6364136223846793005 &+ 1442695040888963407
                return 1000 + Int(state >> 40) % 200_000
            }
        }
        let prefix = ids(200), window = ids(24)

        // Bad inputs throw and leave the cache as it was.
        _ = try engine.append(prefix, predictions: 0)
        check(engine.position == 200, "a prefix in two passes")
        throwsError(GemmaError.self, "no tokens") { _ = try engine.append([], predictions: 0) }
        throwsError(GemmaError.self, "a token past the vocabulary") { _ = try engine.append([5, 262144], predictions: 1) }
        throwsError(GemmaError.self, "a negative token") { _ = try engine.append([-1], predictions: 1) }
        throwsError(GemmaError.self, "more predictions than tokens") { _ = try engine.append([5], predictions: 2) }
        throwsError(GemmaError.self, "more predictions than a pass returns") { _ = try engine.append(ids(40), predictions: 34) }
        throwsError(GemmaError.self, "score rows past the vocabulary") { _ = try engine.scores(after: [5], rows: [262144]) }
        throwsError(GemmaError.self, "no score rows") { _ = try engine.scores(after: [5], rows: []) }
        check(engine.position == 200, "failed calls leave the position")
        let saved = try engine.snapshot()

        // Scores whose only pass crosses the cache's size (200 + 64 > 256): the cache grows first.
        let wide = ids(64), digits = Array(1100..<1110)
        let crossing = try engine.scores(after: wide, rows: digits)
        try engine.restore(saved)
        let grown = try engine.scores(after: wide, rows: digits)
        check(crossing != nil && crossing?.count == 10 && crossing == grown, "scores across a cache growth equal scores after it")
        try engine.restore(saved)

        // Drafted rows in one pass equal one-token steps.
        guard let batch = try engine.append(window, predictions: window.count) else { return check(false, "a pass without an interruption") }
        try engine.restore(saved)
        var steps: [Int] = []
        for id in window { steps += try engine.append([id], predictions: 1) ?? [] }
        check(batch == steps, "24 rows in one pass give the tokens of 24 one-token steps")
        // Rows taken back and appended again.
        engine.truncate(to: 208)
        let again = try engine.append(Array(window[8...]), predictions: 16) ?? []
        check(again == Array(batch[8...]), "rows after a rollback")

        // Another prefix in between, then the first one again (a copy this time).
        try engine.restore(nil)
        _ = try engine.append(ids(40), predictions: 0)
        let other = try engine.snapshot()
        try engine.restore(saved)
        check(try engine.append(window, predictions: window.count) == batch, "a restored prefix gives the same tokens")
        try engine.restore(other)
        check(engine.position == 40, "the other prefix")
        try engine.restore(saved)

        // An interrupted pass leaves the cache as before, and the next pass is exact.
        let long = ids(300)
        guard let whole = try engine.append(long + window, predictions: window.count) else { return check(false, "a long pass") }
        try engine.restore(saved)
        var asked = 0
        let stopped = try engine.append(long + window, predictions: window.count) { asked += 1; return asked == 2 }
        check(stopped == nil && engine.position == 200, "an interruption between passes ends the call and restores the position")
        check(try engine.append(long + window, predictions: window.count) == whole, "the pass after an interruption is exact")
        try engine.restore(saved)
        asked = 0
        check(try engine.append(window, predictions: 8) { asked += 1; return true } == nil && asked == 1, "an interruption before the only pass")
        // A pass that fails in the middle (a bad token in its last chunk) is undone too.
        throwsError(GemmaError.self, "a bad token after two good passes") { _ = try engine.append(long + [262144], predictions: 1) }
        check(engine.position == 200, "a failed long pass restores the position")
        check(try engine.append(long + window, predictions: window.count) == whole, "the pass after a failure is exact")

        // Digit scores: finite, the same for the same input, and after a restore.
        let rows = Array(1100..<1110)
        try engine.restore(saved)
        let scored = try engine.scores(after: window, rows: rows) ?? []
        try engine.restore(saved)
        let rescored = try engine.scores(after: window, rows: rows)
        check(scored.count == 10 && scored.allSatisfy(\.isFinite) && rescored == scored, "ten scores, twice the same")
        // Interrupted scoring: between the passes of a long input, and before a single pass. The cache
        // is as before, and the next scoring is exact.
        try engine.restore(saved)
        let longScores = try engine.scores(after: long + window, rows: rows)
        try engine.restore(saved)
        asked = 0
        let endedScores = try engine.scores(after: long + window, rows: rows) { asked += 1; return asked == 2 }
        check(endedScores == nil && engine.position == 200, "interrupted scoring ends the call and restores the position")
        asked = 0
        check(try engine.scores(after: window, rows: rows) { asked += 1; return true } == nil && asked == 1 && engine.position == 200,
              "an interruption before the only scoring pass")
        check(try engine.scores(after: long + window, rows: rows) == longScores && longScores != nil, "scoring after an interruption is exact")
        check(Set(scored).count > 1, "the scores differ between rows")
        try engine.restore(saved)
        _ = try engine.append(Array(window.dropLast()), predictions: 0)
        check(try engine.scores(after: [window[window.count - 1]], rows: rows) == scored, "scores after rows appended one pass earlier")

        // Past 2,048 positions: the cache grows, rows keep their numbers, and a far draft still equals steps.
        try engine.restore(saved)
        _ = try engine.append(ids(1900), predictions: 0)
        check(engine.position == 2100, "2,100 positions")
        let deep = try engine.snapshot()
        let far = try engine.append(window, predictions: window.count) ?? []
        try engine.restore(deep)
        var farSteps: [Int] = []
        for id in window.prefix(8) { farSteps += try engine.append([id], predictions: 1) ?? [] }
        check(far.count == 24 && Array(far.prefix(8)) == farSteps, "rows past 2,048 positions equal one-token steps")
        // The first prefix survived the growth.
        try engine.restore(saved)
        check(try engine.append(window, predictions: window.count) == batch, "a prefix saved before the cache grew")

        // More positions than the engine keeps: a recoverable error before any pass.
        do {
            _ = try engine.append([Int](repeating: 2000, count: GemmaEngine.maxPositions), predictions: 0)
            check(false, "too many positions: no error")
        } catch GemmaError.tooLong { check(true, "too many positions") } catch { check(false, "too many positions: \(error)") }
        check(engine.position == 224, "the limit leaves the cache as it was")
        try engine.restore(saved)
        check(try engine.append(window, predictions: window.count) == batch, "the engine works after the limit")
        try engine.warm(window[0])
        check(engine.position == 224, "a warm-up pass leaves the cache")

        // Delta snapshots share global KV rows with their base and restore bit-exact from any state.
        try engine.restore(saved)
        let refTokens = ids(400)
        _ = try engine.append(refTokens, predictions: 0)
        let deltaRef = try engine.snapshot(after: saved)
        let fullRef = try engine.snapshot()
        check(deltaRef.byteCount < fullRef.byteCount, "delta snapshot (\(deltaRef.byteCount)) is smaller than full (\(fullRef.byteCount))")
        let refExpected = try engine.append(window, predictions: window.count)
        try engine.restore(nil)
        try engine.restore(deltaRef)
        check(try engine.append(window, predictions: window.count) == refExpected, "delta snapshot restores bit-exact from empty cache")
        try engine.restore(saved)
        try engine.restore(deltaRef)
        check(try engine.append(window, predictions: window.count) == refExpected, "delta snapshot restores bit-exact from parent")

        // Sliding-ring rollback: an interrupted >512-token append from pos=600 wraps the 1024-slot ring and must restore bit-exact.
        try engine.restore(deltaRef) // pos = 600
        let wrapTokens = ids(620)
        var wrapAsked = 0
        let wrapStopped = try engine.append(wrapTokens, predictions: 0) { wrapAsked += 1; return wrapAsked == 5 }
        check(wrapStopped == nil && engine.position == 600, "ring-wrapping interrupted append restores position")
        check(try engine.append(window, predictions: window.count) == refExpected, "ring-wrapping interrupted append restores sliding cache bit-exact")

        // Multi-position scores equal sequential single-position scores bit-for-bit.
        try engine.restore(saved)
        let segA = ids(10), segB = ids(4), segC = ids(4)
        let seqA = try engine.scores(after: segA, rows: rows)
        let seqB = try engine.scores(after: segB, rows: rows)
        let seqC = try engine.scores(after: segC, rows: rows)
        try engine.restore(saved)
        let multi = try engine.scores(after: segA + segB + segC, at: [segA.count - 1, segA.count + segB.count - 1, segA.count + segB.count + segC.count - 1], rows: rows)
        check(multi != nil && multi?.count == 3 && multi?[0] == seqA && multi?[1] == seqB && multi?[2] == seqC,
              "multi-position scores match sequential scores bit-for-bit")

        // Score-only engine (`embedOnGPU: false`) warms cleanly, refuses predictions, and matches GPU-embedding scores bit-for-bit.
        let scoreOnly = try GemmaEngine(folder: model, metallib: metallib, positions: 256, embedOnGPU: false)
        try scoreOnly.warm(window[0])
        check(scoreOnly.position == 0, "score-only warm leaves cache empty")
        throwsError(GemmaError.self, "score-only refuses predictions > 0") { _ = try scoreOnly.append([window[0]], predictions: 1) }
        _ = try scoreOnly.append(prefix, predictions: 0)
        let scoreOnlyRes = try scoreOnly.scores(after: window, rows: rows)
        check(scoreOnlyRes == scored, "score-only engine matches full engine scores bit-for-bit")

        print("gemma4-metal: GPU checks ran")
    }

    static func main() throws {
        try configs()
        let arguments = CommandLine.arguments
        if arguments.count == 3 {
            guard MTLCreateSystemDefaultDevice() != nil else { print("gemma4-metal: no Metal GPU, GPU checks skipped"); exit(failures == 0 ? 0 : 1) }
            try gpu(URL(fileURLWithPath: arguments[1]), URL(fileURLWithPath: arguments[2]))
        }
        print("gemma4-metal: \(checks) checks, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
