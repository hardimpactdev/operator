import Foundation
import MLX

/// `operator-stt cohere` and `operator-stt cohere-check`: see main.swift.
enum CohereTool {
    static func run(directory: URL, language: String, files: [String]) -> Int32 {
        let out = ProtocolOutput()
        Memory.cacheLimit = Worker.cacheLimit
        do {
            let started = ProcessInfo.processInfo.systemUptime
            let metal = CohereBackend.forced == .metal
            let transcriber: any CohereSpeech = try withError {
                if metal { return try MetalCohere(key: SpeechRouting.cohere, directory: directory) }
                return try CohereTranscriber(directory: directory)
            }
            out.emit("loaded", ["backend": (metal ? CohereBackend.metal : .mlx).rawValue,
                                "verifiesExactly": (transcriber as? CohereTranscriber)?.verifiesExactly ?? true,
                                "seconds": ProcessInfo.processInfo.systemUptime - started,
                                "activeMemory": Memory.activeMemory, "peakMemory": Memory.peakMemory])
            Memory.clearCache()
            let environment = ProcessInfo.processInfo.environment
            let paired = environment["OPERATOR_COHERE_PAIRS"] == "1", ids = environment["OPERATOR_COHERE_TOKEN_IDS"] == "1"
            let idle = Double(environment["OPERATOR_COHERE_IDLE"] ?? "") ?? 0
            var draft: [[Int]] = []
            for (index, file) in files.enumerated() {
                let audio = try WAV.read(URL(fileURLWithPath: file))
                if idle > 0 { Thread.sleep(forTimeInterval: idle) }
                let t0 = ProcessInfo.processInfo.systemUptime
                let r = try withError { try transcriber.transcribe(audio, language: language, draft: draft, interrupted: { false })! }
                draft = paired && index % 2 == 0 ? r.tokenIDs : []
                Memory.clearCache()
                out.emit("result", ["file": file, "text": ids ? "" : r.text, "tokenIDs": ids ? r.tokenIDs : [],
                                    "seconds": ProcessInfo.processInfo.systemUptime - t0,
                                    "encode": r.encodeSeconds, "decode": r.decodeSeconds, "tokens": r.tokens, "chunks": r.chunks,
                                    "verified": r.verified, "guarded": r.guarded, "accepted": r.accepted,
                                    "duration": Double(audio.count) / 16000, "peakMemory": Memory.peakMemory])
            }
            return 0
        } catch {
            out.emit("error", ["message": "\(error)"])
            return 1
        }
    }

    /// Candidates for the acoustic check at a place in a transcript: the tokens that follow, and three that do not.
    private static func candidates(_ ids: [Int], at k: Int) -> [[Int]] {
        let real = Array(ids[k..<min(k + 3, ids.count)])
        return [real, Array(real.reversed()) + [real[0]], Array(ids[max(0, k - 3)..<k]), real.map { ($0 + 977) % 16000 + 300 }]
    }

    static func check(directory: URL, language: String, files: [String]) -> Int32 {
        let out = ProtocolOutput()
        Memory.cacheLimit = Worker.cacheLimit
        do {
            let audios = try files.map { try WAV.read(URL(fileURLWithPath: $0)) }
            var tokens: [[[Int]]] = [], scores: [[[Float]]] = [], frames: [MLXArray?] = []
            var summary: [[String: Any]] = []
            // Metal first. Its weights are gone before MLX loads.
            try autoreleasepool {
                let metal = try MetalCohere(key: SpeechRouting.cohere, directory: directory)
                let prompt = try metal.engine.model.tokenizer.prompt(language: language)
                for audio in audios {
                    let cold = try metal.transcribe(audio, language: language, draft: [], interrupted: { false })!
                    let drafted = try metal.transcribe(audio, language: language, draft: cold.tokenIDs, interrupted: { false })!
                    // Stop inside the serial steps (the fourth question), then at once. The next pass must be whole.
                    var asked = 0
                    let stopped = try metal.transcribe(audio, language: language, draft: [], interrupted: { asked += 1; return asked >= 4 })
                    let stoppedAtOnce = try metal.transcribe(audio, language: language, draft: cold.tokenIDs, interrupted: { true })
                    let again = try metal.transcribe(audio, language: language, draft: [], interrupted: { false })!
                    let ids = cold.tokenIDs.first ?? []
                    // Scores and frames for recordings of one chunk.
                    let places = cold.chunks == 1 && ids.count >= 8 ? [2, ids.count / 2, ids.count - 3] : []
                    scores.append(try places.map { try metal.engine.scoreCandidates(audio, prefix: prompt + ids[..<$0], candidates: candidates(ids, at: $0)) })
                    frames.append(cold.chunks == 1 ? metal.encodeFrames(audio) : nil)
                    tokens.append(cold.tokenIDs)
                    summary.append(["tokens": cold.tokens, "chunks": cold.chunks, "draftedEqualsCold": drafted.tokenIDs == cold.tokenIDs,
                                    "accepted": drafted.accepted, "interruptedReturnsNil": stopped == nil && stoppedAtOnce == nil,
                                    "questionsBeforeStop": asked, "passAfterInterruptEqualsCold": again.tokenIDs == cold.tokenIDs])
                }
            }
            Memory.clearCache()
            let mlx = try withError { try CohereTranscriber(directory: directory) }
            let prompt = try mlx.tokenizer.prompt(language: language == "auto" ? nil : language)
            for (index, audio) in audios.enumerated() {
                let reference = mlx.transcribe(audio, language: language)
                var fields = summary[index]
                fields["file"] = files[index]
                fields["tokensEqualMLX"] = reference.tokenIDs == tokens[index]
                // Scores: MLX teacher-forces the same candidates.
                let ids = tokens[index].first ?? []
                if !scores[index].isEmpty, let features = CohereFeatures.compute(audio) {
                    let cache = mlx.model.encode(features)
                    let places = [2, ids.count / 2, ids.count - 3]
                    var worst: Float = 0, sameChoice = 0
                    for (place, metal) in zip(places, scores[index]) {
                        let reference = mlx.scoreCandidates(prefix: prompt + ids[..<place], candidates: candidates(ids, at: place), crossCache: cache)
                        worst = max(worst, zip(metal, reference).map { abs($0 - $1) }.max() ?? 0)
                        if metal.indices.max(by: { metal[$0] < metal[$1] }) == reference.indices.max(by: { reference[$0] < reference[$1] }) { sameChoice += 1 }
                    }
                    fields["scorePlaces"] = places.count
                    fields["scoreSameChoice"] = sameChoice
                    fields["scoreLargestDifference"] = worst
                }
                // Frames: the cosine of each 80 ms frame with MLX's.
                if let metal = frames[index], let reference = mlx.encodeFrames(audio) {
                    let a = metal.asType(.float32), b = reference.asType(.float32)
                    let n = min(a.dim(0), b.dim(0))
                    let cosine = (a[..<n] * b[..<n]).sum(axis: 1) / (MLX.sqrt((a[..<n] * a[..<n]).sum(axis: 1)) * MLX.sqrt((b[..<n] * b[..<n]).sum(axis: 1)))
                    fields["frames"] = [a.dim(0), b.dim(0)]
                    fields["frameCosineLowest"] = cosine.min().item(Float.self)
                }
                out.emit("checked", fields)
            }
            return 0
        } catch {
            out.emit("error", ["message": "\(error)"])
            return 1
        }
    }
}
