// Checks Cohere's shared relative-position table (whisper/Sources/OperatorWhisper/Model/
// CoherePositionTable.swift): every length's slice is bit-identical to the table built for that
// length alone, as each encode did before. Part of scripts/test-whisper.sh; needs no MLX.
import Foundation

@main
struct CoherePositionTests {
    static func main() {
        // The longest encoder input: a 35 s chunk, 160 samples per frame, three stride-2 convolutions.
        var length = 35 * 16000 / 160
        for _ in 0..<3 { length = (length + 2 - 3) / 2 + 1 }
        precondition(length == CoherePositionTable.maxLength, "a 35 s chunk has \(length) positions")
        var checked = 0
        for dim in [1024, 8] {
            for length in [1, 2, 3, 13, 100, 251, 437, 438, 439, 500] {
                let shared = CoherePositionTable.rows(length, dim: dim)
                let alone = CoherePositionTable.computed(length, dim: dim)
                precondition(shared.count == (2 * length - 1) * dim, "length \(length): \(shared.count) values")
                precondition(zip(shared, alone).allSatisfy { $0.bitPattern == $1.bitPattern }, "length \(length), dim \(dim) differs")
                checked += 1
            }
        }
        print("Cohere relative positions: \(checked) lengths bit-identical to a table built per length.")
    }
}
