import Cmlx
import Foundation
import MLX

/// MLX's row-exact switch (whisper/patches/mlx-swift-0.32.2-row-exact.patch). While it is on,
/// quantized matrix products with a few rows run the one-vector kernel per row, so verifying a
/// draft of n tokens gives each position exactly the numbers a one-token step gives. Without it
/// MLX picks a kernel that shares weight loads between rows and sums in another order; the
/// logits then differ in the last bits and a near tie can flip a token. Kernels are chosen when
/// a graph is evaluated, so the switch wraps the evaluation (all MLX work runs on one queue).
enum RowExact {
    // At this key count MLX may switch to two-pass attention depending
    // on query length. Stay serial from here on.
    static let keyLimit: Int = {
        let suffix = GPU.deviceInfo().architecture.last
        return suffix == "s" || suffix == "d" ? 1024 : 4096
    }()

    static func evaluate(_ arrays: [MLXArray]) {
        mlx_operator_set_row_exact(true)
        defer { mlx_operator_set_row_exact(false) }
        eval(arrays)
    }
}

/// `DraftModel` on a cleanup LM and a cache that holds the prompt.
final class QwenDraftModel: DraftModel {
    let model: any CleanupLM
    let cache: [LayerCache]

    init(model: any CleanupLM, cache: [LayerCache]) {
        self.model = model
        self.cache = cache
    }

    /// Positions in the cache.
    var offset: Int {
        for c in cache { if case .attention(let kv) = c { return kv.offset } }
        return 0
    }

    func windowLimit() -> Int { max(1, RowExact.keyLimit - 1 - offset) }

    func verify(_ tokens: [Int]) -> [Int] {
        let logits = model.verify(MLXArray(tokens.map(Int32.init)).reshaped(1, -1), cache: cache)
        let choices = argMax(logits, axis: -1)
        RowExact.evaluate([choices])
        return choices.asArray(Int32.self).map(Int.init)
    }

    /// The logits of every position, for the self-check.
    func verifyLogits(_ tokens: [Int]) -> MLXArray {
        let logits = model.verify(MLXArray(tokens.map(Int32.init)).reshaped(1, -1), cache: cache)
        RowExact.evaluate([logits])
        return logits
    }

    func keep(_ kept: Int, of count: Int) {
        for c in cache { c.keep(kept, of: count) }
    }
}
