import Foundation
import Metal

import CohereMetal

/// The engine is built for exactly Gemma 4 E4B with 4-bit affine weights in groups of 64.
/// Any other model (E2B, another quantization) throws, and the worker loads MLX.
func checkConfig(_ folder: URL) throws {
    guard let data = try? Data(contentsOf: folder.appendingPathComponent("config.json")) else {
        throw EngineError.missingModel(folder.appendingPathComponent("config.json").path)
    }
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw EngineError.badModel("config.json is not JSON") }
    let type = root["model_type"] as? String ?? ""
    let c = root["text_config"] as? [String: Any] ?? root
    let q = root["quantization"] as? [String: Any] ?? root["quantization_config"] as? [String: Any] ?? [:]
    func int(_ from: [String: Any], _ key: String) -> Int? { (from[key] as? NSNumber)?.intValue }
    func number(_ from: [String: Any]?, _ key: String) -> Double? { (from?[key] as? NSNumber)?.doubleValue }
    let rope = c["rope_parameters"] as? [String: Any]
    let sliding = rope?["sliding_attention"] as? [String: Any], full = rope?["full_attention"] as? [String: Any]
    let types = c["layer_types"] as? [String]
    let wanted: [(String, Bool)] = [
        ("model_type", type == "gemma4" || type == "gemma4_text"),
        ("hidden_size", int(c, "hidden_size") == 2560), ("num_hidden_layers", int(c, "num_hidden_layers") == 42),
        ("intermediate_size", int(c, "intermediate_size") == 10240), ("num_attention_heads", int(c, "num_attention_heads") == 8),
        ("num_key_value_heads", int(c, "num_key_value_heads") == 2), ("head_dim", int(c, "head_dim") == 256),
        ("global_head_dim", int(c, "global_head_dim") == 512), ("vocab_size", int(c, "vocab_size") == 262144),
        ("vocab_size_per_layer_input", (int(c, "vocab_size_per_layer_input") ?? 262144) == 262144),
        ("hidden_size_per_layer_input", int(c, "hidden_size_per_layer_input") == 256),
        ("num_kv_shared_layers", int(c, "num_kv_shared_layers") == 18), ("sliding_window", int(c, "sliding_window") == 512),
        ("rms_norm_eps", number(c, "rms_norm_eps").map { abs($0 - 1e-6) < 1e-9 } ?? true),
        ("final_logit_softcapping", number(c, "final_logit_softcapping") == 30),
        ("use_double_wide_mlp", (c["use_double_wide_mlp"] as? Bool ?? false) == false),
        ("tie_word_embeddings", c["tie_word_embeddings"] as? Bool ?? root["tie_word_embeddings"] as? Bool ?? true),
        ("layer_types", types == (0..<42).map { $0 % 6 == 5 ? "full_attention" : "sliding_attention" }),
        ("sliding rope_theta", (number(sliding, "rope_theta") ?? 10000) == 10000),
        ("full rope_theta", (number(full, "rope_theta") ?? 1_000_000) == 1_000_000),
        ("partial_rotary_factor", (number(full, "partial_rotary_factor") ?? 0.25) == 0.25),
        ("rope_type", (full?["rope_type"] as? String ?? "proportional") == "proportional"),
        ("quantization bits", int(q, "bits") == 4), ("quantization group_size", int(q, "group_size") == 64),
        ("quantization mode", (q["mode"] as? String ?? "affine") == "affine"),
    ]
    if let wrong = wanted.first(where: { !$0.1 }) { throw EngineError.badModel("not Gemma 4 E4B 4-bit (\(wrong.0))") }
}

struct Matrix {
    let w: Ref
    let sb: Ref
}

private let tensorPrefix = "language_model.model."

private struct Q4 {
    let w, scales, biases: SafeTensors.Tensor

    init(_ file: SafeTensors, _ key: String, rows: Int, cols: Int) throws {
        let path = tensorPrefix + key
        w = try file.tensor(path + ".weight", "U32", bytes: rows * cols / 2, shape: [rows, cols / 8])
        let shape = [rows, cols / 64]
        let bytes = rows * (cols / 64) * 2
        scales = try file.tensor(path + ".scales", "BF16", bytes: bytes, shape: shape)
        biases = try file.tensor(path + ".biases", "BF16", bytes: bytes, shape: shape)
    }
}

// Preserve both BF16 bit patterns, including when the file payload starts unaligned.
private func interleave(
    _ scales: UnsafeRawPointer, _ biases: UnsafeRawPointer,
    into target: UnsafeMutableRawPointer, groups: Int
) {
    let out = target.assumingMemoryBound(to: UInt16.self)
    for i in 0..<groups {
        out[2 * i] = scales.loadUnaligned(fromByteOffset: 2 * i, as: UInt16.self)
        out[2 * i + 1] = biases.loadUnaligned(fromByteOffset: 2 * i, as: UInt16.self)
    }
}

private struct Upload {
    let file: SafeTensors
    private(set) var matrices = [String: (w: Int, sb: Int)]()
    private(set) var norms = [String: Int]()
    private var size = 0
    private struct Job {
        let offset, end: Int
        let fill: (UnsafeMutableRawPointer) -> Void
    }
    private var jobs = [Job]()

    init(_ file: SafeTensors) { self.file = file }

    // Only the start of a binding is aligned. Fused projections have no padding between sources.
    private mutating func align() { size = (size + 255) & ~255 }

    private mutating func append(bytes: Int, fill: @escaping (UnsafeMutableRawPointer, Int, Int) -> Void) {
        let stripe = 1 << 20
        for start in stride(from: 0, to: bytes, by: stripe) {
            let count = min(stripe, bytes - start)
            jobs.append(Job(offset: size + start, end: size + start + count) { fill($0, start, count) })
        }
        size += bytes
    }

    private mutating func copy(_ tensor: SafeTensors.Tensor) {
        let source = file.base + tensor.start
        append(bytes: tensor.count) { target, start, count in
            target.copyMemory(from: source + start, byteCount: count)
        }
    }

    mutating func norm(_ key: String, _ count: Int) throws {
        let tensor = try file.tensor(tensorPrefix + key, "BF16", bytes: count * 2, shape: [count])
        align()
        norms[key] = size
        copy(tensor)
    }

    mutating func matrix(_ cols: Int, _ sources: [(String, Int)]) throws {
        let parts = try sources.map { try Q4(file, $0.0, rows: $0.1, cols: cols) }
        align()
        let w = size
        for part in parts { copy(part.w) }
        align()
        matrices[sources[0].0] = (w, size)
        for part in parts {
            let scales = file.base + part.scales.start
            let biases = file.base + part.biases.start
            append(bytes: part.scales.count * 2) { target, start, count in
                interleave(scales + start / 2, biases + start / 2, into: target, groups: count / 4)
            }
        }
    }

    func run(device: MTLDevice, queue: MTLCommandQueue) throws -> MTLBuffer {
        let capacity = 64 << 20
        let length = (size + 3) & ~3
        guard let target = device.makeBuffer(length: length, options: .storageModePrivate),
            let staging = device.makeBuffer(length: capacity, options: .storageModeShared)
        else {
            throw EngineError.gpu("could not allocate Gemma weights or staging buffer")
        }
        defer { _ = staging.setPurgeableState(.empty) }
        var first = 0
        while first < jobs.count {
            let start = jobs[first].offset
            var end = first + 1
            while end < jobs.count && jobs[end].end - start <= capacity { end += 1 }
            let batch = jobs[first..<end]
            let base = staging.contents()
            DispatchQueue.concurrentPerform(iterations: batch.count) { i in
                let job = batch[batch.startIndex + i]
                job.fill(base + (job.offset - start))
            }
            let bytes = (jobs[end - 1].end - start + 3) & ~3
            try autoreleasepool {
                guard let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else {
                    throw EngineError.gpu("could not encode Gemma weight upload")
                }
                blit.copy(from: staging, sourceOffset: 0, to: target, destinationOffset: start, size: bytes)
                blit.endEncoding()
                cb.commit()
                cb.waitUntilCompleted()
                if let error = cb.error { throw error }
                guard cb.status == .completed else {
                    throw EngineError.gpu("Gemma weight upload did not complete")
                }
            }
            first = end
        }
        return target
    }
}

final class Weights {
    let matrices: [String: Matrix]
    let norms: [String: Ref]
    let embedOnGPU: Bool

    private let file: SafeTensors
    private let ple: Q4
    private let embedQ4: Q4?
    private let scratch: Matrix
    private let embedScratch: Matrix?
    private let pickScratch: Matrix?
    private static let vocab = 262144, pleCols = 10752, embedCols = 2560, batchRows = 128, maxPicks = 16

    func matrix(_ key: String) throws -> Matrix {
        guard let found = matrices[key] else { throw EngineError.badModel("no matrix \(key)") }
        return found
    }

    func norm(_ key: String) throws -> Ref {
        guard let found = norms[key] else { throw EngineError.badModel("no tensor \(key)") }
        return found
    }

    /// Nothing joins the residency set until every allocation succeeded: a load that throws leaves none behind.
    init(_ directory: URL, gpu: GPU, embedOnGPU: Bool = true) throws {
        self.embedOnGPU = embedOnGPU
        let device = gpu.device, queue = gpu.queue
        let file = try SafeTensors(directory.appendingPathComponent("model.safetensors"))
        self.file = file
        ple = try Q4(file, "embed_tokens_per_layer", rows: Self.vocab, cols: Self.pleCols)
        embedQ4 = embedOnGPU ? nil : try Q4(file, "embed_tokens", rows: Self.vocab, cols: Self.embedCols)
        var upload = Upload(file)
        if embedOnGPU {
            try upload.matrix(2560, [("embed_tokens", Self.vocab)])
        }
        try upload.matrix(2560, [("per_layer_model_projection", Self.pleCols)])
        try upload.norm("per_layer_projection_norm.weight", 256)
        try upload.norm("norm.weight", 2560)
        for i in 0..<42 {
            let l = "layers.\(i)."
            let a = l + "self_attn."
            let d = i % 6 == 5 ? 512 : 256
            for name in [
                "input_layernorm", "post_attention_layernorm", "pre_feedforward_layernorm",
                "post_feedforward_layernorm", "post_per_layer_input_norm",
            ] {
                try upload.norm(l + name + ".weight", 2560)
            }
            try upload.norm(l + "layer_scalar", 1)
            try upload.norm(a + "q_norm.weight", d)
            var qkv = [(a + "q_proj", 8 * d)]
            if i < 24 {
                try upload.norm(a + "k_norm.weight", d)
                qkv += [(a + "k_proj", 2 * d), (a + "v_proj", 2 * d)]
            }
            try upload.matrix(2560, qkv)
            try upload.matrix(8 * d, [(a + "o_proj", 2560)])
            try upload.matrix(2560, [(l + "mlp.gate_proj", 10240), (l + "mlp.up_proj", 10240)])
            try upload.matrix(10240, [(l + "mlp.down_proj", 2560)])
            try upload.matrix(2560, [(l + "per_layer_input_gate", 256)])
            try upload.matrix(256, [(l + "per_layer_projection", 2560)])
        }
        let target = try upload.run(device: device, queue: queue)
        func ref(_ offset: Int) -> Ref { Ref(buffer: target, offset: offset) }
        matrices = upload.matrices.mapValues { Matrix(w: ref($0.w), sb: ref($0.sb)) }
        norms = upload.norms.mapValues(ref)

        let elements = Self.batchRows * Self.pleCols
        guard let buffer = device.makeBuffer(length: elements / 2 + elements / 64 * 4, options: .storageModeShared)
        else {
            throw EngineError.gpu("could not allocate Gemma per-layer embedding scratch")
        }
        scratch = Matrix(w: Ref(buffer: buffer, offset: 0), sb: Ref(buffer: buffer, offset: elements / 2))
        var extraBuffers: [MTLBuffer] = []
        if !embedOnGPU {
            let eElems = Self.batchRows * Self.embedCols
            let pElems = Self.maxPicks * Self.embedCols
            guard let eBuf = device.makeBuffer(length: eElems / 2 + eElems / 64 * 4, options: .storageModeShared),
                  let pBuf = device.makeBuffer(length: pElems / 2 + pElems / 64 * 4, options: .storageModeShared)
            else {
                throw EngineError.gpu("could not allocate Gemma embedding gather scratch")
            }
            embedScratch = Matrix(w: Ref(buffer: eBuf, offset: 0), sb: Ref(buffer: eBuf, offset: eElems / 2))
            pickScratch = Matrix(w: Ref(buffer: pBuf, offset: 0), sb: Ref(buffer: pBuf, offset: pElems / 2))
            extraBuffers = [eBuf, pBuf]
        } else {
            embedScratch = nil
            pickScratch = nil
        }
        gpu.add(target)
        gpu.add(buffer)
        for b in extraBuffers { gpu.add(b) }
    }

    private func gatherRows(_ source: Q4, into dst: Matrix, cols: Int, rows: [Int]) {
        let wBytes = cols / 2
        let groups = cols / 64
        let w = dst.w.buffer.contents() + dst.w.offset
        let sb = dst.sb.buffer.contents() + dst.sb.offset
        for (row, token) in rows.enumerated() {
            (w + row * wBytes).copyMemory(from: file.base + source.w.start + token * wBytes, byteCount: wBytes)
            let at = token * groups * 2
            interleave(
                file.base + source.scales.start + at, file.base + source.biases.start + at,
                into: sb + row * groups * 4, groups: groups)
        }
    }

    /// The caller finishes reading the previous batch before reusing this scratch.
    func gather(_ tokens: [Int]) throws -> Matrix {
        guard tokens.count <= Self.batchRows, tokens.allSatisfy({ (0..<Self.vocab).contains($0) }) else {
            throw GemmaError.badInput("a token id is outside the vocabulary")
        }
        gatherRows(ple, into: scratch, cols: Self.pleCols, rows: tokens)
        return scratch
    }

    func gatherEmbed(_ tokens: [Int]) throws -> Matrix {
        guard let embedQ4, let embedScratch else { return try matrix("embed_tokens") }
        guard tokens.count <= Self.batchRows, tokens.allSatisfy({ (0..<Self.vocab).contains($0) }) else {
            throw GemmaError.badInput("a token id is outside the vocabulary")
        }
        gatherRows(embedQ4, into: embedScratch, cols: Self.embedCols, rows: tokens)
        return embedScratch
    }

    func gatherPick(_ rows: [Int]) throws -> Matrix {
        guard let embedQ4, let pickScratch else { return try matrix("embed_tokens") }
        guard rows.count <= Self.maxPicks, rows.allSatisfy({ (0..<Self.vocab).contains($0) }) else {
            throw GemmaError.badInput("pick row outside the vocabulary")
        }
        gatherRows(embedQ4, into: pickScratch, cols: Self.embedCols, rows: rows)
        return pickScratch
    }
}
