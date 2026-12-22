import Foundation

/// Shared interface for cleanup model tokenizers (Qwen3.5 and Gemma 4).
protocol CleanupTokenizer: AnyObject, TokenCounter {
    var bosToken: Int? { get }
    var turnStart: Int { get }
    var turnEnd: Int { get }
    var endOfText: Int { get }
    var assistantRole: String { get }
    var usesEmptyThink: Bool { get }
    func token(_ name: String) throws -> Int
    func encode(_ text: String) -> [Int]
    func decode(_ ids: [Int]) -> String
}

extension QwenTokenizer: CleanupTokenizer {
    var bosToken: Int? { nil }
    var turnStart: Int { imStart }
    var turnEnd: Int { imEnd }
    var assistantRole: String { "assistant\n" }
    var usesEmptyThink: Bool { true }
}

/// Gemma 4 SentencePiece-style BPE tokenizer (`tokenizer.json`: Replace ' ' -> '▁', BPE merges,
/// `<0xXX>` UTF-8 byte fallback, no special-token matching inside plain text).
final class GemmaTokenizer: CleanupTokenizer {
    func tokenCount(_ text: Scalars) -> Int { encode(String(text)).count }
    func cutsBeforeComma(after last: Unicode.Scalar) -> Bool { false }

    let bosToken: Int?
    let turnStart: Int
    let turnEnd: Int
    let endOfText: Int
    var assistantRole: String { "model\n" }
    var usesEmptyThink: Bool { false }

    /// Keyed by code points, like `ByteLevelBPE.cache`: `String` keys compare by canonical
    /// equivalence, so ";" (U+003B) and the Greek question mark (U+037E) would be one key.
    /// Gemma 4's vocabulary has 434 such pairs. Read with `ExactJSON` for the same reason.
    private let vocab: [Scalars: Int32]
    /// The pieces of one code point: what `encode` starts from.
    private let scalarIDs: [Unicode.Scalar: Int32]
    private let idToPiece: [String]
    private let byteTokens: [Int32]
    /// Packed (leftID << 32 | rightID) -> (rank, mergedID)
    private let merges: [UInt64: (rank: Int32, merged: Int32)]

    private static let space: Unicode.Scalar = " ", metaspace: Unicode.Scalar = "\u{2581}"

    init(directory: URL) throws {
        // Read with ExactJSON: `JSONSerialization` and `[String: Int]` each lose pieces that differ
        // only by a leading U+FEFF or by canonical equivalence, and which one differs between launches.
        let root = try ExactJSON(Data(contentsOf: directory.appendingPathComponent("tokenizer.json")))
        guard let model = root["model"], let rawVocab = model["vocab"]?.members else {
            throw TokenizerError(description: "Gemma tokenizer.json has no vocabulary")
        }

        // A corrupt file must fail here, not crash the worker: every id is a whole number, and
        // the ids are dense (below the number of entries), which also bounds `idToPiece`.
        var entries: [(id: Int, piece: Scalars)] = []
        entries.reserveCapacity(rawVocab.count)
        for (piece, id) in rawVocab {
            guard let id = id.integer else {
                throw TokenizerError(description: "Gemma tokenizer.json has a vocabulary id that is not a whole number")
            }
            entries.append((id, piece))
        }
        // Added tokens come last: their content wins, as before.
        if let addedTokens = root["added_tokens"] {
            guard let addedTokens = addedTokens.elements else {
                throw TokenizerError(description: "Gemma tokenizer.json has invalid added tokens")
            }
            for item in addedTokens {
                guard let id = item["id"]?.integer, let content = item["content"]?.scalars else {
                    throw TokenizerError(description: "Gemma tokenizer.json has an added token without a whole id and content")
                }
                entries.append((id, content))
            }
        }
        let limit = min(entries.count, Int(Int32.max))
        if let bad = entries.first(where: { $0.id < 0 || $0.id >= limit }) {
            throw TokenizerError(description: "Gemma tokenizer.json has token id \(bad.id), outside 0..<\(limit)")
        }

        var pieces = [String](repeating: "", count: limit)
        var vocabMap = Dictionary<Scalars, Int32>(minimumCapacity: entries.count)
        for (id, piece) in entries {
            pieces[id] = String(piece)
            vocabMap[piece] = Int32(id)
        }

        var single = Dictionary<Unicode.Scalar, Int32>()
        for (piece, id) in vocabMap where piece.count == 1 { single[piece[0]] = id }

        var byteIDs = [Int32](repeating: 0, count: 256)
        for b in 0..<256 {
            byteIDs[b] = vocabMap[String(format: "<0x%02X>", b).scalars] ?? 0
        }

        var mergeMap = Dictionary<UInt64, (rank: Int32, merged: Int32)>(minimumCapacity: 520_000)
        func addMerge(_ rank: Int, _ left: Scalars, _ right: Scalars) {
            guard let lID = vocabMap[left], let rID = vocabMap[right], let mID = vocabMap[left + right] else { return }
            mergeMap[GemmaTokenizer.pair(lID, rID)] = (Int32(rank), mID)
        }
        for (rank, merge) in (model["merges"]?.elements ?? []).enumerated() {
            if let pair = merge.elements, pair.count == 2, let left = pair[0].scalars, let right = pair[1].scalars {
                addMerge(rank, left, right)
            } else if let line = merge.scalars, let sp = line.firstIndex(of: GemmaTokenizer.space) {
                addMerge(rank, Array(line[..<sp]), Array(line[(sp + 1)...]))
            }
        }

        self.vocab = vocabMap
        self.scalarIDs = single
        self.idToPiece = pieces
        self.byteTokens = byteIDs
        self.merges = mergeMap

        guard let bos = vocabMap["<bos>".scalars],
              let start = vocabMap["<|turn>".scalars],
              let end = vocabMap["<turn|>".scalars],
              let eos = vocabMap["<eos>".scalars] else {
            throw TokenizerError(description: "Gemma tokenizer.json is missing required turn/eos tokens")
        }
        self.bosToken = Int(bos)
        self.turnStart = Int(start)
        self.turnEnd = Int(end)
        self.endOfText = Int(eos)
    }

    private static func pair(_ left: Int32, _ right: Int32) -> UInt64 {
        (UInt64(UInt32(bitPattern: left)) << 32) | UInt64(UInt32(bitPattern: right))
    }

    func token(_ name: String) throws -> Int {
        guard let id = vocab[name.scalars] else { throw TokenizerError(description: "Gemma tokenizer has no \(name)") }
        return Int(id)
    }

    /// The piece of an id with its exact code points; nil outside the vocabulary.
    func piece(_ id: Int) -> String? {
        idToPiece.indices.contains(id) ? idToPiece[id] : nil
    }

    func encode(_ text: String) -> [Int] {
        guard !text.isEmpty else { return [] }
        var ids: [Int32] = []
        ids.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            // Normalizer: Replace(' ' -> '▁'), by code point (a space before a combining mark too).
            let scalar = scalar == GemmaTokenizer.space ? GemmaTokenizer.metaspace : scalar
            if let id = scalarIDs[scalar] {
                ids.append(id)
            } else {
                UTF8.encode(scalar) { ids.append(byteTokens[Int($0)]) }
            }
        }
        if ids.count < 2 { return ids.map(Int.init) }

        // Standard BPE merge loop over IDs (no string allocations).
        while ids.count >= 2 {
            var bestRank = Int32.max
            var bestKey: UInt64 = 0
            var bestMerged: Int32 = 0
            for i in 0..<(ids.count - 1) {
                let key = GemmaTokenizer.pair(ids[i], ids[i + 1])
                if let entry = merges[key], entry.rank < bestRank {
                    bestRank = entry.rank
                    bestKey = key
                    bestMerged = entry.merged
                }
            }
            if bestRank == Int32.max { break }
            var next: [Int32] = []
            next.reserveCapacity(ids.count)
            var i = 0
            while i < ids.count {
                if i + 1 < ids.count {
                    let key = GemmaTokenizer.pair(ids[i], ids[i + 1])
                    if key == bestKey {
                        next.append(bestMerged)
                        i += 2
                        continue
                    }
                }
                next.append(ids[i])
                i += 1
            }
            ids = next
        }
        return ids.map(Int.init)
    }

    func decode(_ ids: [Int]) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(ids.count * 4)
        for id in ids where id >= 0 && id < idToPiece.count {
            let piece = idToPiece[id]
            if let byte = GemmaTokenizer.byte(piece) {
                bytes.append(byte)
            } else {
                for scalar in piece.unicodeScalars {
                    UTF8.encode(scalar == GemmaTokenizer.metaspace ? GemmaTokenizer.space : scalar) { bytes.append($0) }
                }
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// The byte of a `<0xXX>` fallback piece.
    private static func byte(_ piece: String) -> UInt8? {
        let utf8 = Array(piece.utf8)
        guard utf8.count == 6, utf8.starts(with: Array("<0x".utf8)), utf8[5] == UInt8(ascii: ">") else { return nil }
        return UInt8(String(decoding: utf8[3..<5], as: UTF8.self), radix: 16)
    }
}
