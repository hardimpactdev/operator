import Foundation

struct TokenizerError: Error, CustomStringConvertible {
    let description: String
}

/// GPT-2 style byte-level BPE from a Hugging Face `tokenizer.json`: the vocabulary, the merge
/// ranks and the byte <-> character table. Whisper's and Qwen's tokenizers share it; each brings
/// its own pre-tokenizer pattern and special tokens.
final class ByteLevelBPE {
    let vocab: [String: Int]
    private let tokens: [String?]
    private let sparseTokens: [Int: String]

    func token(_ id: Int) -> String? {
        tokens.indices.contains(id) ? tokens[id] : sparseTokens[id]
    }
    /// Added tokens (`<|endoftext|>`, `<|im_start|>`, ...) by content.
    private(set) var special: [String: Int] = [:]
    private var ranks: [String: Int] = [:]  // "left right" -> merge rank
    private var byteToChar: [Character] = []
    private var charToByte: [Character: UInt8] = [:]
    /// Keyed by code points: String keys would merge canonically equivalent pieces.
    private var cache: [Scalars: [Int]] = [:]
    static let cacheLimit = 50_000

    /// `tokenizer.json`'s pre_tokenizer (the rest of the parsed file is not kept: it is large).
    let preTokenizer: [String: Any]?

    init(directory: URL) throws {
        let json = try autoreleasepool {
            try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("tokenizer.json"))) as? [String: Any]
        }
        guard let json, let model = json["model"] as? [String: Any], let vocab = model["vocab"] as? [String: Int],
              let merges = model["merges"] as? [Any]
        else { throw TokenizerError(description: "tokenizer.json is not a BPE tokenizer") }
        preTokenizer = json["pre_tokenizer"] as? [String: Any]
        self.vocab = vocab
        let addedTokens = json["added_tokens"] as? [[String: Any]] ?? []
        // Bound storage by the number of entries, even for tokenizers with sparse special IDs.
        var dense = [String?](repeating: nil, count: vocab.count + addedTokens.count)
        var sparse: [Int: String] = [:]
        func store(_ token: String, at id: Int) {
            if dense.indices.contains(id) { dense[id] = token }
            else { sparse[id] = token }
        }
        for (token, id) in vocab { store(token, at: id) }
        var ranks: [String: Int] = [:]
        ranks.reserveCapacity(merges.count)
        for (rank, merge) in merges.enumerated() {
            if let s = merge as? String {
                ranks[s] = rank
            } else if let pair = merge as? [String], pair.count == 2 {
                ranks[pair[0] + " " + pair[1]] = rank
            }
        }
        self.ranks = ranks
        for added in addedTokens {
            guard let content = added["content"] as? String, let id = added["id"] as? Int else { continue }
            special[content] = id
            store(content, at: id)
        }
        tokens = dense
        sparseTokens = sparse

        // GPT-2 bytes_to_unicode.
        var bs: [Int] = Array(33...126) + Array(161...172) + Array(174...255)
        var cs = bs
        var n = 0
        for b in 0..<256 where !bs.contains(b) {
            bs.append(b)
            cs.append(256 + n)
            n += 1
        }
        var table = [Character](repeating: " ", count: 256)
        for (b, c) in zip(bs, cs) {
            let ch = Character(UnicodeScalar(c)!)
            table[b] = ch
            charToByte[ch] = UInt8(b)
        }
        byteToChar = table
    }

    /// The id of a special or ordinary token by its text.
    func id(_ name: String) throws -> Int {
        guard let v = special[name] ?? vocab[name] else { throw TokenizerError(description: "tokenizer.json lacks \(name)") }
        return v
    }

    /// Token ids of one pre-tokenized piece.
    func encodePiece(_ piece: String) -> [Int] {
        let key = piece.scalars
        if let hit = cache[key] { return hit }
        let mapped = String(piece.utf8.map { byteToChar[Int($0)] })
        let tokens = bpe(mapped).map { vocab[$0]! }
        // Screen text brings ever new pieces; the worker runs for days, so the cache is bounded.
        if cache.count >= ByteLevelBPE.cacheLimit { cache.removeAll(keepingCapacity: true) }
        cache[key] = tokens
        return tokens
    }

    private func bpe(_ word: String) -> [String] {
        var parts = word.unicodeScalars.map { String($0) }
        if parts.count < 2 { return parts }
        while true {
            var best: (rank: Int, index: Int)? = nil
            for i in 0..<(parts.count - 1) {
                if let r = ranks[parts[i] + " " + parts[i + 1]], best == nil || r < best!.rank {
                    best = (r, i)
                }
            }
            guard let chosen = best else { break }
            let left = parts[chosen.index], right = parts[chosen.index + 1]
            var merged: [String] = []
            var i = 0
            while i < parts.count {
                if i < parts.count - 1, parts[i] == left, parts[i + 1] == right {
                    merged.append(left + right)
                    i += 2
                } else {
                    merged.append(parts[i])
                    i += 1
                }
            }
            parts = merged
            if parts.count == 1 { break }
        }
        return parts
    }

    /// The bytes a token stands for; special tokens keep their text.
    func bytes(_ id: Int) -> [UInt8] {
        guard let token = token(id) else { return [] }
        var bytes: [UInt8] = []
        for ch in token {
            if let b = charToByte[ch] {
                bytes.append(b)
            } else {
                bytes += Array(String(ch).utf8)
            }
        }
        return bytes
    }
}
