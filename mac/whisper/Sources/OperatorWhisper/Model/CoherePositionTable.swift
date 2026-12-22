import Foundation

/// NeMo's RelPositionalEncoding values without MLX: row i holds the sinusoids of relative position
/// `length - 1 - i`, for i in 0..<2·length−1. One table for the longest encoder input (a 35 s
/// chunk) holds every shorter length's rows, centred: position p sits at row `maxLength − 1 − p`,
/// so a length's rows are the slice starting at `maxLength − length`. Each value is computed with
/// the same Float arithmetic as `computed`, so a slice is bit-identical to building the table anew.
enum CoherePositionTable {
    /// Encoder positions of a 35 s chunk (`CohereTranscriber.chunks` never makes a longer one):
    /// 3,500 feature frames (one per 160 samples), then three stride-2 convolutions (kernel 3, padding 1).
    static let maxLength = 438

    /// The rows for `length` relative positions, (2·length−1) × dim, from the shared table. Longer
    /// inputs (none expected) are computed directly.
    static func rows(_ length: Int, dim: Int) -> [Float] {
        guard length <= maxLength else { return computed(length, dim: dim) }
        let full = table(dim: dim)
        let first = (maxLength - length) * dim
        return Array(full[first..<(first + (2 * length - 1) * dim)])
    }

    /// The table built for one length, as every encode did before 2026-11-11.
    static func computed(_ length: Int, dim: Int) -> [Float] {
        let count = 2 * length - 1
        var pe = [Float](repeating: 0, count: count * dim)
        for i in 0..<count {
            let position = Float(length - 1 - i)
            for j in stride(from: 0, to: dim, by: 2) {
                let div = exp(Float(j) * -(log(Float(10000)) / Float(dim)))
                pe[i * dim + j] = sin(position * div)
                pe[i * dim + j + 1] = cos(position * div)
            }
        }
        return pe
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var tables: [Int: [Float]] = [:]

    private static func table(dim: Int) -> [Float] {
        lock.lock(); defer { lock.unlock() }
        if let table = tables[dim] { return table }
        let table = computed(maxLength, dim: dim)
        tables[dim] = table
        return table
    }
}
