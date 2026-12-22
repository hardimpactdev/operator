import Foundation
import Metal

import CohereMetal

private struct Layer {
    let qkv, o, gateUp, down, pleGate, pleOut: Matrix
    let input, qGain, kGain, post, preFF, postFF, postPLE, scalar: Ref
    init(_ w: Weights, _ i: Int) throws {
        let l = "layers.\(i)."
        let a = l + "self_attn."
        qkv = try w.matrix(a + "q_proj")
        o = try w.matrix(a + "o_proj")
        gateUp = try w.matrix(l + "mlp.gate_proj")
        down = try w.matrix(l + "mlp.down_proj")
        pleGate = try w.matrix(l + "per_layer_input_gate")
        pleOut = try w.matrix(l + "per_layer_projection")
        input = try w.norm(l + "input_layernorm.weight")
        qGain = try w.norm(a + "q_norm.weight")
        // Layers 24 to 41 read the keys of layer 22 or 23 and have no key gain of their own.
        kGain = i < 24 ? try w.norm(a + "k_norm.weight") : qGain
        post = try w.norm(l + "post_attention_layernorm.weight")
        preFF = try w.norm(l + "pre_feedforward_layernorm.weight")
        postFF = try w.norm(l + "post_feedforward_layernorm.weight")
        postPLE = try w.norm(l + "post_per_layer_input_norm.weight")
        scalar = try w.norm(l + "layer_scalar")
    }
}

/// Gemma 4 E4B (4-bit) on Metal kernels, without MLX. Token ids in, greedy token ids or scores out.
///
/// The engine keeps one row of keys and values per position, in order. A caller appends rows, takes rows
/// back (`truncate`), and saves or restores a prefix (`snapshot`, `restore`). Every row's numbers are the
/// same in every batch, so verifying several drafted tokens equals decoding them one at a time.
/// Not thread safe: one caller at a time. Every failure throws; nothing traps.
public final class GemmaEngine {
    /// Rows in one forward pass, and predictions one pass can return.
    public static let maxRows = 128, maxPredictions = 33
    /// Positions the engine can hold. Global-layer storage starts smaller and doubles on demand.
    public static let maxPositions = 8192
    /// Sliding layers attend to the last 512 positions and live in a fixed 1024-slot ring (>= 512 + maxRows).
    static let slidingWindow = 512, slidingRing = 1024
    static let vocabulary = 262144

    /// A saved prefix: the keys and values of the first `count` positions.
    /// Sliding layers keep only the active 512-row window; a delta snapshot also shares global rows with `parent`.
    public final class Snapshot {
        public let count: Int
        fileprivate let parent: Snapshot?
        fileprivate let baseCount: Int
        fileprivate let buffer: MTLBuffer?
        public var byteCount: Int { buffer?.length ?? 0 }
        fileprivate init(count: Int, parent: Snapshot? = nil, baseCount: Int = 0, buffer: MTLBuffer?) {
            self.count = count
            self.parent = parent
            self.baseCount = baseCount
            self.buffer = buffer
        }
    }

    private let gpu: GPU
    private let weights: Weights
    private let layers: [Layer]
    public let embedOnGPU: Bool
    private let ids, h, normed, projected, ple, qkv, query, context, gate, blocks, splitPartials, splitMeta, answers, picks, scores: Ref
    private var keys: [Ref] = [], values: [Ref] = [], rope: [Ref] = []
    private let embedding: Matrix?
    private let projection: Matrix
    private let finalNorm, pleNorm: Ref
    private var capacity = 0
    /// The snapshot whose full cache state (global + active sliding window) the cache currently holds unchanged.
    private weak var held: Snapshot?
    /// A snapshot whose global rows [0..<count] are currently intact in the cache (even after appending past it).
    private weak var globalOrigin: Snapshot?
    /// Rows in the cache.
    public private(set) var position = 0

    private static func isGlobal(_ i: Int) -> Bool { i % 6 == 5 }
    /// Bytes of keys (or values) per position in cache `i`: two heads of 256 or 512 BF16 values.
    private static func width(_ i: Int) -> Int { isGlobal(i) ? 2048 : 1024 }
    private static func aligned(_ n: Int) -> Int { (n + 255) & ~255 }

    /// `metallib`: gemma-kernels.metallib (scripts/build-whisper.sh compiles it from Kernels.metal).
    /// Set `embedOnGPU: false` for score-only (`scores(after:rows:)`) engines to avoid uploading the 405 MB embedding table.
    public init(folder: URL, metallib: URL, positions: Int = 1536, embedOnGPU: Bool = true) throws {
        try checkConfig(folder)
        let gpu = try GPU(metallib: metallib)
        self.gpu = gpu
        self.embedOnGPU = embedOnGPU
        let weights = try Weights(folder, gpu: gpu, embedOnGPU: embedOnGPU)
        self.weights = weights
        layers = try (0..<42).map { try Layer(weights, $0) }
        embedding = embedOnGPU ? try weights.matrix("embed_tokens") : nil
        projection = try weights.matrix("per_layer_model_projection")
        finalNorm = try weights.norm("norm.weight")
        pleNorm = try weights.norm("per_layer_projection_norm.weight")
        func rows(_ n: Int) throws -> Ref { try gpu.allocate(Self.maxRows * n * 2) }
        ids = try rows(2)
        h = try rows(2560)
        normed = try rows(2560)
        ple = try rows(10752)
        // `query` (1 MiB) is live only from `heads` to `flashSplit`; `projected` (2.625 MiB) is dead there.
        projected = try rows(10752)
        query = projected
        context = try rows(4096)
        // `qkv` (1.5 MiB), `splitPartials`+`splitMeta` (8.03 MiB), `gate` (5 MiB) and `blocks` (8.25 MiB) have
        // disjoint lifetimes and share one work buffer.
        let splitOutBytes = Self.aligned(Self.maxRows * 2 * 4 * 4 * 512 * 4)
        let splitMetaBytes = Self.aligned(Self.maxRows * 2 * 4 * 2 * 16)
        let blocksBytes = embedOnGPU ? Self.maxPredictions * 32768 * 8 : 0
        let workBytes = max(blocksBytes, max(splitOutBytes + splitMetaBytes, max(Self.maxRows * 20480 * 2, Self.maxRows * 6144 * 2)))
        let work = try gpu.allocate(workBytes)
        qkv = work
        gate = work
        blocks = work
        splitPartials = work
        splitMeta = work.advanced(splitOutBytes)
        answers = try gpu.allocate(Self.maxPredictions * 8)
        picks = try gpu.allocate(16 * 4)
        scores = try gpu.allocate(16 * 16 * 4)
        // Allocate the 20 sliding KV caches once at their fixed 1024-slot ring size; global caches grow in `reserve`.
        keys = Array(repeating: Ref(buffer: work.buffer, offset: 0), count: 24)
        values = Array(repeating: Ref(buffer: work.buffer, offset: 0), count: 24)
        for i in 0..<24 where !Self.isGlobal(i) {
            keys[i] = try gpu.allocate(Self.slidingRing * Self.width(i))
            values[i] = try gpu.allocate(Self.slidingRing * Self.width(i))
        }
        try reserve(max(positions, Self.maxRows))
    }

    /// Makes room for `needed` positions in the global KV caches and RoPE tables, keeping existing rows.
    /// Throws past `maxPositions`.
    private func reserve(_ needed: Int) throws {
        guard needed > capacity else { return }
        guard needed <= Self.maxPositions else { throw GemmaError.tooLong(needed: needed, limit: Self.maxPositions) }
        let size = min(Self.maxPositions, max(needed, capacity * 2))
        var newGlobalKeys: [Int: Ref] = [:], newGlobalValues: [Int: Ref] = [:], newRope: [Ref] = []
        do {
            for i in 0..<24 where Self.isGlobal(i) {
                newGlobalKeys[i] = try gpu.allocate(size * Self.width(i))
                newGlobalValues[i] = try gpu.allocate(size * Self.width(i))
            }
            // Sliding heads rotate all 128 pairs (d=256); global heads rotate only their first 64 pairs (d=512).
            for (d, pairCount) in [(256, 128), (512, 64)] {
                let table = try gpu.allocate(size * pairCount * 8)
                let pairs = table.buffer.contents().assumingMemoryBound(to: SIMD2<Float>.self)
                for i in 0..<pairCount {
                    let f: Float = pow(d == 512 ? 1e6 : 1e4, -2 * Float(i) / Float(d))
                    for pos in 0..<size {
                        let a = Float(pos) * f
                        pairs[pos * pairCount + i] = SIMD2(cos(a), sin(a))
                    }
                }
                newRope.append(table)
            }
            if position > 0 && capacity > 0 {
                let moves: [(from: Ref, to: Ref, bytes: Int)] = (0..<24).filter(Self.isGlobal).flatMap { i in
                    [(keys[i], newGlobalKeys[i]!, position * Self.width(i)),
                     (values[i], newGlobalValues[i]!, position * Self.width(i))]
                }
                try copy(gpu, moves)
            }
        } catch {
            for buffer in (Array(newGlobalKeys.values) + Array(newGlobalValues.values) + newRope).map(\.buffer) {
                gpu.remove(buffer)
            }
            throw error
        }
        if capacity > 0 {
            for i in 0..<24 where Self.isGlobal(i) {
                gpu.remove(keys[i].buffer)
                gpu.remove(values[i].buffer)
            }
        }
        for old in rope { gpu.remove(old.buffer) }
        for (i, ref) in newGlobalKeys { keys[i] = ref }
        for (i, ref) in newGlobalValues { values[i] = ref }
        rope = newRope
        capacity = size
        gpu.commit()
    }

    // MARK: Prefixes

    private func isAncestor(_ candidate: Snapshot, of node: Snapshot?) -> Bool {
        var cur = node
        while let s = cur {
            if s === candidate { return true }
            cur = s.parent
        }
        return false
    }

    private func slidingMoves(_ buffer: MTLBuffer, startOffset: Int, count: Int, save: Bool) -> (moves: [(from: Ref, to: Ref, bytes: Int)], nextOffset: Int) {
        let winCount = min(count, Self.slidingWindow)
        let winStart = count - winCount
        let firstSlot = winStart & (Self.slidingRing - 1)
        let firstLen = min(winCount, Self.slidingRing - firstSlot)
        let secondLen = winCount - firstLen
        var at = startOffset
        var list: [(from: Ref, to: Ref, bytes: Int)] = []
        for i in 0..<24 where !Self.isGlobal(i) {
            let w = Self.width(i)
            for cache in [keys[i], values[i]] {
                if firstLen > 0 {
                    let b1 = firstLen * w
                    let ringRef = cache.advanced(firstSlot * w), savedRef = Ref(buffer: buffer, offset: at)
                    list.append(save ? (ringRef, savedRef, b1) : (savedRef, ringRef, b1))
                    at += b1
                }
                if secondLen > 0 {
                    let b2 = secondLen * w
                    let ringRef = cache, savedRef = Ref(buffer: buffer, offset: at)
                    list.append(save ? (ringRef, savedRef, b2) : (savedRef, ringRef, b2))
                    at += b2
                }
            }
        }
        return (list, at)
    }

    private func globalMoves(_ buffer: MTLBuffer, startOffset: Int, from: Int, to: Int, save: Bool) -> (moves: [(from: Ref, to: Ref, bytes: Int)], nextOffset: Int) {
        let rows = to - from
        var at = startOffset
        var list: [(from: Ref, to: Ref, bytes: Int)] = []
        guard rows > 0 else { return (list, at) }
        for i in 0..<24 where Self.isGlobal(i) {
            let w = Self.width(i)
            let bytes = rows * w
            for cache in [keys[i], values[i]] {
                let cacheRef = cache.advanced(from * w), savedRef = Ref(buffer: buffer, offset: at)
                list.append(save ? (cacheRef, savedRef, bytes) : (savedRef, cacheRef, bytes))
                at += bytes
            }
        }
        return (list, at)
    }

    /// Saves the cache's rows. If `base` is given and its global rows are still intact in the cache,
    /// stores only the global delta after `base` plus the active 512-row sliding window.
    public func snapshot(after base: Snapshot? = nil) throws -> Snapshot {
        guard position > 0 else { return Snapshot(count: 0, buffer: nil) }
        let useParent: Snapshot? = {
            guard let base, base.buffer != nil, base.count > 0, base.count < position,
                  isAncestor(base, of: globalOrigin)
            else { return nil }
            return base
        }()
        let baseCount = useParent?.count ?? 0
        let winCount = min(position, Self.slidingWindow)
        let slidingBytes = 20 * 2 * winCount * 1024
        let globalBytes = 4 * 2 * (position - baseCount) * 2048
        let totalBytes = slidingBytes + globalBytes
        guard let buffer = gpu.device.makeBuffer(length: totalBytes, options: .storageModeShared) else {
            throw EngineError.gpu("no buffer of \(totalBytes) bytes")
        }
        let g = globalMoves(buffer, startOffset: 0, from: baseCount, to: position, save: true)
        let s = slidingMoves(buffer, startOffset: g.nextOffset, count: position, save: true)
        try copy(gpu, g.moves + s.moves)
        let saved = Snapshot(count: position, parent: useParent, baseCount: baseCount, buffer: buffer)
        held = saved
        globalOrigin = saved
        return saved
    }

    /// The cache holds exactly `snapshot`'s rows afterwards (none for nil).
    public func restore(_ snapshot: Snapshot?) throws {
        guard let snapshot, let buffer = snapshot.buffer else {
            position = 0
            held = nil
            globalOrigin = nil
            return
        }
        if held !== snapshot {
            try reserve(snapshot.count)
            // Build the chain of delta snapshots whose global rows are not already intact in the cache.
            var chain: [Snapshot] = []
            var cur: Snapshot? = snapshot
            while let node = cur {
                if isAncestor(node, of: globalOrigin) && node.count <= position {
                    break
                }
                chain.append(node)
                cur = node.parent
            }
            var list: [(from: Ref, to: Ref, bytes: Int)] = []
            for node in chain.reversed() {
                if let nBuf = node.buffer {
                    list += globalMoves(nBuf, startOffset: 0, from: node.baseCount, to: node.count, save: false).moves
                }
            }
            let globalBytes = 4 * 2 * (snapshot.count - snapshot.baseCount) * 2048
            list += slidingMoves(buffer, startOffset: globalBytes, count: snapshot.count, save: false).moves
            // Not held while the copy runs: a copy that fails leaves no claim on the rows.
            held = nil
            globalOrigin = nil
            try copy(gpu, list)
            held = snapshot
            globalOrigin = snapshot
        }
        position = snapshot.count
    }

    /// Saves only the active 512-row sliding window so a multi-chunk `append` that wraps the ring can roll back.
    private func saveSlidingUndo() throws -> MTLBuffer {
        let winCount = min(position, Self.slidingWindow)
        let bytes = 20 * 2 * winCount * 1024
        guard let buffer = gpu.device.makeBuffer(length: bytes, options: .storageModeShared) else {
            throw EngineError.gpu("no sliding undo buffer of \(bytes) bytes")
        }
        try copy(gpu, slidingMoves(buffer, startOffset: 0, count: position, save: true).moves)
        return buffer
    }

    private func restoreSlidingUndo(_ buffer: MTLBuffer, to count: Int) {
        try? copy(gpu, slidingMoves(buffer, startOffset: 0, count: count, save: false).moves)
    }

    /// Takes back the rows from `count` on.
    public func truncate(to count: Int) {
        guard count >= 0, count < position else { return }
        position = count
        if let held, count < held.count { self.held = nil }
        if let origin = globalOrigin, count < origin.count { self.globalOrigin = nil }
    }

    // MARK: Passes

    /// Appends `tokens` and returns the greedy next token after each of the last `predictions` rows.
    /// Long inputs run in passes of at most `maxRows`; `interrupted` is asked between them. Nil when it
    /// said yes: the cache is then as before the call.
    public func append(_ tokens: [Int], predictions: Int, interrupted: () -> Bool = { false }) throws -> [Int]? {
        guard !tokens.isEmpty else { throw GemmaError.badInput("no tokens") }
        guard predictions >= 0, predictions <= min(Self.maxPredictions, tokens.count) else {
            throw GemmaError.badInput("\(predictions) predictions for \(tokens.count) tokens")
        }
        if predictions > 0 && !embedOnGPU {
            throw GemmaError.badInput("predictions require embedOnGPU")
        }
        let start = position
        // If this append could overwrite live sliding-window slots of `start` before returning, save a
        // lightweight sliding-only backup so an interrupt or error restores `start` bit-exact.
        let needsUndo = start > 0 && start + tokens.count > Self.slidingRing + max(0, start - Self.slidingWindow)
        let savedHeld = held
        let savedOrigin = globalOrigin
        let undoBuffer = needsUndo ? try saveSlidingUndo() : nil
        func rollback() {
            truncate(to: start)
            if let undoBuffer {
                restoreSlidingUndo(undoBuffer, to: start)
                if let savedHeld, savedHeld.count <= start { held = savedHeld }
                if let savedOrigin, savedOrigin.count <= start { globalOrigin = savedOrigin }
            }
        }
        do {
            try reserve(start + tokens.count)
            var done = 0
            // Chunking never changes a row. The predictions stay in the last pass.
            while tokens.count - done > Self.maxRows {
                if interrupted() {
                    rollback()
                    return nil
                }
                let count = min(Self.maxRows, tokens.count - done - predictions) / 32 * 32
                _ = try forward(Array(tokens[done..<done + count]), output: 0)
                done += count
            }
            if interrupted() {
                rollback()
                return nil
            }
            return try forward(Array(tokens[done...]), output: predictions)
        } catch {
            rollback()
            throw error
        }
    }

    /// How many of `wanted` optional rows (a draft) fit after `rows` more rows at `position`.
    /// A draft never makes a reply that fits fail at the position limit.
    public static func draftRoom(_ wanted: Int, position: Int, rows: Int, limit: Int = maxPositions) -> Int {
        max(0, min(wanted, limit - position - rows))
    }

    /// Appends `tokens` and returns the score of each vocabulary row in `rows` (at most 16) for the token
    /// after the last one: the softcapped logit, as the head computes it. `interrupted` is asked before
    /// every pass. Nil when it said yes: the cache is then as before the call.
    public func scores(after tokens: [Int], rows: [Int], interrupted: () -> Bool = { false }) throws -> [Float]? {
        guard !tokens.isEmpty else { throw GemmaError.badInput("no tokens") }
        return try scores(after: tokens, at: [tokens.count - 1], rows: rows, interrupted: interrupted)?.first
    }

    /// Appends `tokens` and returns the softcapped logits for `rows` (at most 16) at each 0-based index
    /// in `positions` (at most 16, all within the final `maxRows` tokens). Used for speculative decision batching.
    public func scores(after tokens: [Int], at positions: [Int], rows: [Int], interrupted: () -> Bool = { false }) throws -> [[Float]]? {
        guard !rows.isEmpty, rows.count <= 16, rows.allSatisfy({ (0..<Self.vocabulary).contains($0) }) else {
            throw GemmaError.badInput("score rows outside the vocabulary")
        }
        guard !tokens.isEmpty else { throw GemmaError.badInput("no tokens") }
        guard !positions.isEmpty, positions.count <= 16,
              positions.allSatisfy({ (0..<tokens.count).contains($0) })
        else {
            throw GemmaError.badInput("score positions out of range")
        }
        let head = tokens.count > Self.maxRows ? tokens.count - Self.maxRows : 0
        guard positions.min()! >= head else {
            throw GemmaError.badInput("score positions span more than \(Self.maxRows) rows")
        }
        let start = position
        let needsUndo = start > 0 && start + tokens.count > Self.slidingRing + max(0, start - Self.slidingWindow)
        let savedHeld = held
        let savedOrigin = globalOrigin
        let undoBuffer = needsUndo ? try saveSlidingUndo() : nil
        func rollback() {
            truncate(to: start)
            if let undoBuffer {
                restoreSlidingUndo(undoBuffer, to: start)
                if let savedHeld, savedHeld.count <= start { held = savedHeld }
                if let savedOrigin, savedOrigin.count <= start { globalOrigin = savedOrigin }
            }
        }
        do {
            // Room for every row first: the last pass may be the one that crosses the cache's size.
            try reserve(start + tokens.count)
            if head > 0 {
                var done = 0
                while done < head {
                    if interrupted() {
                        rollback()
                        return nil
                    }
                    let count = min(Self.maxRows, head - done)
                    _ = try forward(Array(tokens[done..<done + count]), output: 0)
                    done += count
                }
            }
            if interrupted() {
                rollback()
                return nil
            }
            let wanted = picks.buffer.contents().assumingMemoryBound(to: UInt32.self)
            for (i, row) in rows.enumerated() { wanted[i] = UInt32(row) }
            _ = try forward(Array(tokens[head...]), output: 0, pickRows: rows, pickPositions: positions.map { $0 - head })
            let found = scores.buffer.contents().assumingMemoryBound(to: Float.self)
            let result = (0..<positions.count).map { qi in
                (0..<rows.count).map { found[qi * 16 + $0] }
            }
            guard result.allSatisfy({ $0.allSatisfy(\.isFinite) }) else { throw EngineError.gpu("a score is not a number") }
            return result
        } catch {
            rollback()
            throw error
        }
    }

    /// One pass over one token that leaves the cache as it was: wakes the GPU path after an idle period.
    public func warm(_ token: Int) throws {
        let start = position
        _ = try append([token], predictions: embedOnGPU ? 1 : 0)
        truncate(to: start)
    }

    private func forward(_ tokens: [Int], output: Int, pickRows: [Int] = [], pickPositions: [Int] = []) throws -> [Int] {
        let m = tokens.count, offset = position, pick = pickRows.count
        guard m > 0, m <= Self.maxRows, output <= min(Self.maxPredictions, m), offset + m <= capacity else {
            throw GemmaError.badInput("a pass of \(m) rows at \(offset)")
        }
        let gathered = try weights.gather(tokens)
        let embedMat = try weights.gatherEmbed(tokens)
        let pickMat = pick > 0 ? try weights.gatherPick(pickRows) : nil
        let tokenIDs = ids.buffer.contents().assumingMemoryBound(to: UInt32.self)
        for (i, id) in tokens.enumerated() { tokenIDs[i] = UInt32(id) }
        // Layers 24..41 share layer 22/23's KV caches and write no KV of their own:
        // - Pure prefill (`output == 0 && pickPositions.isEmpty`) stops right after layer 23 writes its KV cache.
        // - Otherwise, layer 23 post-KV and layers 24..41 narrow to only the rows from `firstNeeded` on.
        let needOutput = output > 0 || !pickPositions.isEmpty
        var firstNeeded = m
        if output > 0 { firstNeeded = min(firstNeeded, m - output) }
        if let minPick = pickPositions.min() { firstNeeded = min(firstNeeded, minPick) }
        let drop = needOutput ? firstNeeded : m
        let keep = m - drop
        let pass = try Pass(gpu)
        do {
            // Every row has the same arithmetic in every tile. Full 32-row tiles first,
            // then one tile of 8, 16 or 24 rows for the rest.
            func mm(_ a: Matrix, _ x: Ref, _ y: Ref, _ n: Int, _ k: Int, _ count: Int,
                    _ op: Int = 0, _ layer: Int = 0, pleRef: Ref? = nil) throws {
                let pRef = pleRef ?? ple
                // More K stripes keep a narrow matrix from waiting on one long chain.
                let stripes = op == 3 ? 16 : op == 0 && n <= 6144 && k >= 2048 ? 8 : 4
                let full = count / 32 * 32
                let rest = count - full
                if full > 0 {
                    try pass.run("mm\(stripes)_4\(op)", Args(full, n, k, 0, layer), [a.w, a.sb, x, y, pRef], n / 8, full / 32, stripes * 32)
                }
                if rest > 0 {
                    try pass.run("mm\(stripes)_\((rest + 7) / 8)\(op)", Args(rest, n, k, 0, layer),
                                 [a.w, a.sb, x.advanced(full * k * 2), y.advanced(full * (op == 2 ? 32768 * 8 : n * 2)),
                                  pRef.advanced(full * 10752 * 2)], n / 8, 1, stripes * 32)
                }
            }
            try pass.run("lookup", Args(m, 2560, 0, 0, embedOnGPU ? 0 : 2), [embedMat.w, embedMat.sb, ids, h], 10, m)
            try pass.run("lookup", Args(m, 10752, 0, 0, 1), [gathered.w, gathered.sb, ids, ple], 42, m)
            try mm(projection, h, projected, 10752, 2560, m)
            try pass.run("norm", Args(m, 256, 0, 0, 3), [projected, pleNorm, ple, h], 42 * m)
            try pass.run("norm", Args(m, 2560), [h, layers[0].input, normed, h], m)
            for (i, l) in layers.enumerated() {
                let global = Self.isGlobal(i)
                let d = global ? 512 : 256
                let source = i < 24 ? i : (global ? 23 : 22)
                let heads = i < 24 ? 12 : 8
                let qRows = i <= 23 ? m : keep
                let qPos = i <= 23 ? offset : offset + drop
                try mm(l.qkv, normed, qkv, heads * d, 2560, qRows)
                try pass.run("heads", Args(qRows, heads, d, qPos),
                             [qkv, l.qGain, l.kGain, query, keys[source], values[source], rope[global ? 1 : 0]], qRows * heads, 1, 32)
                if i == 23 && !needOutput { break }
                let rows = i >= 23 ? keep : m
                let pos = i >= 23 ? offset + drop : offset
                let qRef = i == 23 && drop > 0 ? query.advanced(drop * 8 * d * 2) : query
                let hRef = i >= 23 && drop > 0 ? h.advanced(drop * 2560 * 2) : h
                let pRef = i >= 23 && drop > 0 ? ple.advanced(drop * 10752 * 2) : ple
                try pass.run("flashSplit", Args(rows, 0, d, pos),
                             [qRef, keys[source], values[source], splitPartials, splitMeta], 8, rows, 128)
                try pass.run("flashReduce", Args(rows, 0, d, pos),
                             [splitPartials, splitMeta, context], 2, rows, 128)
                try mm(l.o, context, projected, 2560, d * 8, rows)
                try pass.run("pairNorm", Args(rows, 2560, 0, 0, 1), [projected, l.post, hRef, l.scalar, l.preFF, normed], rows)
                try mm(l.gateUp, normed, gate, 10240, 2560, rows, 1)
                try mm(l.down, gate, projected, 2560, 10240, rows)
                try pass.run("norm", Args(rows, 2560, 0, 0, 1), [projected, l.postFF, hRef, l.scalar], rows)
                try mm(l.pleGate, hRef, gate, 256, 2560, rows, 3, i, pleRef: pRef)
                try mm(l.pleOut, gate, projected, 2560, 256, rows)
                try pass.run("pairNorm", Args(rows, 2560, 0, 0, 2),
                             [projected, l.postPLE, hRef, l.scalar, i == 41 ? finalNorm : layers[i + 1].input, normed], rows)
            }
            if output > 0, let embedding {
                let outRef = keep > output ? normed.advanced((keep - output) * 2560 * 2) : normed
                try mm(embedding, outRef, blocks, 262144, 2560, output, 2)
                try pass.run("best", Args(output, 32768), [blocks, answers], output)
            }
            if pick > 0, let pickMat {
                for (qi, pos) in pickPositions.enumerated() {
                    try pass.run("pick", Args(pick, 0, 2560, pos - drop, embedOnGPU ? 0 : 1),
                                 [pickMat.w, pickMat.sb, normed, picks, scores.advanced(qi * 16 * 4)], pick, 1, 32)
                }
            }
        } catch {
            pass.abandon()
            throw error
        }
        // The CPU reads `answers` and `scores` only after this returns: the pass has completed.
        try pass.finish()
        position = offset + m
        // Invalidate `held` if global rows below `held.count` changed OR if the sliding ring wrapped over `held`'s window.
        if let held, (held.count > offset || offset + m > Self.slidingRing + max(0, held.count - Self.slidingWindow)) {
            self.held = nil
        }
        if let origin = globalOrigin, origin.count > offset {
            self.globalOrigin = nil
        }
        let result = answers.buffer.contents().assumingMemoryBound(to: Float.self)
        let chosen = answers.buffer.contents().assumingMemoryBound(to: UInt32.self)
        var out: [Int] = []
        for i in 0..<output {
            let id = Int(chosen[2 * i + 1])
            guard result[2 * i].isFinite, id < Self.vocabulary else {
                position = offset
                throw EngineError.gpu("a logit is not a number")
            }
            out.append(id)
        }
        return out
    }
}
