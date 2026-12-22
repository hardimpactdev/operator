// Checks for the Metal engine (whisper/Sources/CohereMetal). Part of scripts/test-whisper.sh; needs no MLX.
//
//   cohere-metal-checks [<model folder> <cohere-kernels.metallib> <wav>]
//
// 1. Always: a corrupt or truncated model.safetensors throws (the worker then falls back to MLX); it never traps.
// 2. With the cached mlx-community/cohere-transcribe-2.0-8bit snapshot, the built kernels and a synthetic 16 kHz
//    mono 16-bit recording of 5 to 25 s: the engine on the GPU. Interrupted passes, candidates that cannot be
//    scored, and scores over more than 256 tokens. Prints counts only, no text.
import Foundation
import Metal

@main
struct CohereMetalChecks {
    nonisolated(unsafe) static var checks = 0, failures = 0

    static func check(_ ok: Bool, _ what: @autoclosure () -> String) {
        checks += 1
        if !ok { failures += 1; print("FAIL \(what())") }
    }

    static func throwsEngineError(_ what: String, _ body: () throws -> Void) {
        do { try body(); check(false, "\(what): no error") } catch is EngineError { check(true, what) } catch { check(false, "\(what): \(error)") }
    }

    // MARK: safetensors

    /// A file of: the header's length (or `length`), the header, `data` bytes.
    static func file(_ header: String, length: UInt64? = nil, data: Int = 0) throws -> URL {
        var bytes = Data()
        withUnsafeBytes(of: (length ?? UInt64(header.utf8.count)).littleEndian) { bytes.append(contentsOf: $0) }
        bytes.append(Data(header.utf8))
        bytes.append(Data(count: data))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("safetensors-\(UUID().uuidString)")
        try bytes.write(to: url)
        return url
    }

    static func rejects(_ header: String, length: UInt64? = nil, data: Int = 0, _ what: String) throws {
        let url = try file(header, length: length, data: data)
        defer { try? FileManager.default.removeItem(at: url) }
        throwsEngineError(what) { _ = try SafeTensors(url) }
    }

    static func safeTensors() throws {
        // A well-formed file gives its tensors, checked by type, size and shape.
        let good = try file(#"{"__metadata__":{"format":"mlx"},"a.weight":{"dtype":"U32","shape":[2,4],"data_offsets":[0,32]},"a.scales":{"dtype":"BF16","shape":[2,1],"data_offsets":[32,36]}}"#, data: 36)
        defer { try? FileManager.default.removeItem(at: good) }
        let tensors = try SafeTensors(good)
        check(try tensors.tensor("a.weight", "U32", bytes: 32, shape: [2, 4]).count == 32, "a tensor by type, size and shape")
        check(try tensors.floats("a.scales", 2) == [0, 0], "BF16 values")
        throwsEngineError("another shape") { _ = try tensors.tensor("a.weight", "U32", bytes: 32, shape: [4, 2]) }
        throwsEngineError("another type") { _ = try tensors.tensor("a.weight", "BF16", bytes: 32) }
        throwsEngineError("another size") { _ = try tensors.tensor("a.weight", "U32", bytes: 16) }
        throwsEngineError("a missing tensor") { _ = try tensors.tensor("missing", "U32", bytes: 32) }

        // Header lengths that no Int holds, or that pass the end of the file.
        let header = #"{"a":{"dtype":"U8","shape":[4],"data_offsets":[0,4]}}"#
        try rejects(header, length: .max, data: 4, "a header length of 2^64 - 1")
        try rejects(header, length: UInt64(Int.max), data: 4, "a header length of Int.max")
        try rejects(header, length: UInt64(Int.max) - 7, data: 4, "8 + the header length overflows")
        try rejects(header, length: UInt64(header.utf8.count) + 100, data: 4, "a header longer than the file")
        try rejects(header, length: 0, data: 4, "an empty header")
        try rejects("not json at all", "a header that is not JSON")
        try rejects("[1, 2, 3]", "a header that is not an object")

        // A truncated file.
        let short = FileManager.default.temporaryDirectory.appendingPathComponent("safetensors-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: short) }
        for count in [0, 3, 8] {
            try Data(count: count).write(to: short)
            throwsEngineError("a file of \(count) bytes") { _ = try SafeTensors(short) }
        }
        throwsEngineError("no file") { _ = try SafeTensors(short.appendingPathExtension("absent")) }
        try rejects(#"{"a":{"dtype":"U8","shape":[64],"data_offsets":[0,64]}}"#, data: 16, "tensor data cut short")

        // Tensor offsets that overflow, run backwards or leave the file.
        for offsets in ["[0,9223372036854775807]", "[9223372036854775807,9223372036854775807]", "[-9223372036854775808,4]", "[-4,0]", "[4,0]", "[0,5]",
                        "[0]", "[0,4,8]", "[0,1e30]", "[0.5,4.5]", #"["0","4"]"#, "[0,18446744073709551615]"] {
            try rejects(#"{"a":{"dtype":"U8","shape":[4],"data_offsets":\#(offsets)}}"#, data: 4, "data_offsets \(offsets)")
        }
        try rejects(#"{"a":{"dtype":"U8","shape":[4]}}"#, data: 4, "no data_offsets")
        try rejects(#"{"a":"tensor"}"#, data: 4, "an entry that is not an object")

        // Shapes that do not match the bytes, are negative or overflow, and unknown types.
        for shape in ["[2,2,2]", "[3]", "[-4]", "[-2,-2]", "[4611686018427387904,4]", "[9223372036854775807,9223372036854775807]", "[1.5,2]", #""4""#, "[]"] {
            try rejects(#"{"a":{"dtype":"U8","shape":\#(shape),"data_offsets":[0,4]}}"#, data: 4, "shape \(shape)")
        }
        try rejects(#"{"a":{"dtype":"F32","shape":[4],"data_offsets":[0,4]}}"#, data: 4, "four fp32 values in four bytes")
        try rejects(#"{"a":{"dtype":"U32","shape":[4611686018427387904],"data_offsets":[0,0]}}"#, "an element count whose bytes overflow")
        try rejects(#"{"a":{"dtype":"COMPLEX","shape":[4],"data_offsets":[0,4]}}"#, data: 4, "an unknown type")
        try rejects(#"{"a":{"shape":[4],"data_offsets":[0,4]}}"#, data: 4, "no type")
    }

    // MARK: passes

    /// A pass with nothing committed (as after Metal gave no command buffer) waits for nothing and does not trap.
    static func emptyPass() throws {
        guard let queue = MTLCreateSystemDefaultDevice()?.makeCommandQueue() else { return }
        let pass = Pass(queue)
        pass.commit()
        for index in [-1, 0, 1, 7] { pass.wait(forCommit: index) }
        try pass.wait()
        check(pass.commits == 0 && !pass.failed, "a pass with no commits waits for no command buffer")
    }

    // MARK: the engine

    static func samples(_ url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url)
        var at = 12
        while at + 8 <= data.count {
            let length = Int(data[at + 4]) | Int(data[at + 5]) << 8 | Int(data[at + 6]) << 16 | Int(data[at + 7]) << 24
            if data[at..<at + 4] == Data("data".utf8) {
                return stride(from: at + 8, to: min(at + 8 + length, data.count) - 1, by: 2).map {
                    Float(Int16(truncatingIfNeeded: Int(data[$0]) | Int(data[$0 + 1]) << 8)) / 32768
                }
            }
            at += 8 + length + (length & 1)
        }
        throw EngineError.badModel("no audio data in \(url.path)")
    }

    static func engine(model: String, kernels: String, wav: String) throws {
        var options = Engine.Options()
        options.metallib = URL(fileURLWithPath: kernels)
        let engine = try Engine(folder: URL(fileURLWithPath: model), options: options)
        let audio = try samples(URL(fileURLWithPath: wav))
        func tokens(draft: [[Int]] = []) throws -> [[Int]]? { try engine.transcribe(audio, language: "en", draft: draft)?.tokenIDs }
        guard let reference = try tokens(), reference.count == 1, reference[0].count >= 12 else {
            return check(false, "the recording must give one chunk of at least 12 tokens")
        }
        let ids = reference[0], prompt = try engine.model.tokenizer.prompt(language: "en")

        // An interrupted pass returns nil wherever it stops, again and again, and the next pass is exact. The n-th
        // question stops the pass: before the chunk, after the encoder, then between batches of serial steps.
        for round in 0..<3 {
            for stopAt in 1...8 {
                var asked = 0
                let stopped = try engine.transcribe(audio, language: "en", interrupted: { asked += 1; return asked >= stopAt })
                // A short text can end before the question that would stop it.
                check(stopped == nil || asked < stopAt, "round \(round): a pass stopped at question \(stopAt) returns nil")
            }
            // With a draft: it is verified, then the pass stops inside its serial steps.
            var asked = 0
            check(try engine.transcribe(audio, language: "en", draft: [Array(ids.prefix(4))], interrupted: { asked += 1; return asked >= 3 }) == nil,
                  "round \(round): a drafted pass stopped in its serial steps returns nil")
            check(try tokens() == reference, "round \(round): the pass after the interruptions is exact")
        }
        check(try tokens(draft: reference) == reference, "a pass with the whole draft is exact")

        // Candidates that cannot be scored give -infinity and leave the engine ready.
        let never = -Float.infinity
        check(try engine.scoreCandidates(audio, prefix: prompt, candidates: []).isEmpty, "no candidates, no scores")
        check(try engine.scoreCandidates(audio, prefix: prompt, candidates: [[], [16384], [-1], [ids[0], 99_999]]) == [never, never, never, never],
              "empty candidates and tokens outside the vocabulary")
        check(try engine.scoreCandidates(audio, prefix: [], candidates: [[ids[0]]]) == [never], "an empty prefix")
        check(try engine.scoreCandidates(audio, prefix: prompt + [16384], candidates: [[ids[0]]]) == [never], "a prefix outside the vocabulary")
        check(try engine.scoreCandidates([0, 0, 0], prefix: prompt, candidates: [[ids[0]]]) == [never], "three samples of audio")
        let long = [Int](repeating: ids[1], count: 1024 - prompt.count)
        let mixed = try engine.scoreCandidates(audio, prefix: prompt, candidates: [long + [ids[1]], [16384], long, Array(ids.prefix(3))])
        check(mixed[0] == never && mixed[1] == never && mixed[2].isFinite && mixed[3].isFinite, "1,025 positions are refused beside 1,024 that are scored: \(mixed)")
        check(try tokens(draft: [[ids[0], 16384, ids[1], ids[2], -5]]) == reference, "a draft with tokens outside the vocabulary is not verified")
        check(try tokens() == reference, "the pass after the refused candidates is exact")

        // Scores. The real text beats the same tokens reversed.
        let short = try engine.scoreCandidates(audio, prefix: prompt, candidates: [Array(ids.prefix(6)), Array(ids.prefix(6).reversed())])
        check(short[0] > short[1] && short[0] > -6, "the transcript's first tokens score \(short[0]), reversed \(short[1])")
        // Teacher forcing over 316 and 552 tokens: the candidate starts 20 rows before a batch of 256 rows ends, so its
        // score comes from two batches. The whole must equal the sum of its parts.
        for (boundary, length) in [(256, 80), (512, 60)] {
            let filler = (0..<boundary - 20 - prompt.count + length).map { ids[$0 % ids.count] }
            let prefix = prompt + filler.dropLast(length), a = Array(filler.suffix(length).prefix(15)), b = Array(filler.suffix(length - 15))
            let whole = try engine.scoreCandidates(audio, prefix: prefix, candidates: [a + b])[0]
            let first = try engine.scoreCandidates(audio, prefix: prefix, candidates: [a])[0]
            let second = try engine.scoreCandidates(audio, prefix: prefix + a, candidates: [b])[0]
            check(whole.isFinite && abs(whole - (first + second)) < 0.02 * Float(length),
                  "\(prefix.count + length) tokens across row \(boundary): \(whole) against \(first) + \(second)")
        }
        check(try tokens() == reference, "the pass after scoring is exact")
    }

    static func main() throws {
        try safeTensors()
        try emptyPass()
        let safetensorsChecks = checks
        let arguments = CommandLine.arguments
        if arguments.count == 4 { try engine(model: arguments[1], kernels: arguments[2], wav: arguments[3]) }
        print("cohere-metal-checks: \(checks - failures)/\(checks) passed (\(safetensorsChecks) without a model"
              + (arguments.count == 4 ? ", \(checks - safetensorsChecks) on the engine)" : "; the engine's need a model, the kernels and a recording)"))
        exit(failures == 0 ? 0 : 1)
    }
}
