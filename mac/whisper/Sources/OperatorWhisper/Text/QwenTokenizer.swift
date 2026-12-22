import Foundation

/// Qwen's tokenizer (Qwen3 and Qwen3.5): NFC, the pre-tokenizer pattern from `tokenizer.json`
/// (Qwen3.5's also keeps combining marks with letters), byte-level BPE. Text never turns into
/// special tokens: the chat markup (`<|im_start|>` ...) is added by id, so dictated text that
/// looks like markup stays text. Checked against Hugging Face's tokenizers in whisper-checks.
final class QwenTokenizer: TokenCounter {
    func tokenCount(_ text: Scalars) -> Int { encode(String(text)).count }

    /// Qwen3.5's split pattern ends a letter, mark or number piece before a comma (no alternative
    /// matches across it, none looks behind, and NFC composes nothing onto a comma), so text ending
    /// in one of those is cut there whatever follows. Other patterns (Qwen3's lacks marks in
    /// letter runs) are always counted whole.
    func cutsBeforeComma(after last: Unicode.Scalar) -> Bool {
        guard cutsAfterWords else { return false }
        let string = String(last) as NSString
        return QwenTokenizer.wordCharacter.firstMatch(in: string as String, range: NSRange(location: 0, length: string.length)) != nil
    }

    static let qwen35Pattern = #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?[\p{L}\p{M}]+|\p{N}| ?[^\s\p{L}\p{M}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#
    private static let wordCharacter = try! NSRegularExpression(pattern: #"^[\p{L}\p{M}\p{N}]$"#)
    private let cutsAfterWords: Bool

    private let bpe: ByteLevelBPE
    private let pattern: NSRegularExpression
    let imStart: Int
    let imEnd: Int
    let endOfText: Int

    init(directory: URL) throws {
        let bpe = try ByteLevelBPE(directory: directory)
        self.bpe = bpe
        var source: String?
        let pre = bpe.preTokenizer
        for step in (pre?["pretokenizers"] as? [[String: Any]] ?? [pre].compactMap { $0 }) where step["type"] as? String == "Split" {
            source = (step["pattern"] as? [String: Any])?["Regex"] as? String
        }
        guard let source else { throw TokenizerError(description: "tokenizer.json has no split pattern") }
        pattern = try NSRegularExpression(pattern: source)
        cutsAfterWords = source == QwenTokenizer.qwen35Pattern
        imStart = try bpe.id("<|im_start|>")
        imEnd = try bpe.id("<|im_end|>")
        endOfText = try bpe.id("<|endoftext|>")
    }

    /// An added token's id (`<think>`).
    func token(_ name: String) throws -> Int { try bpe.id(name) }

    func encode(_ text: String) -> [Int] {
        let normalized = text.precomposedStringWithCanonicalMapping
        let ns = normalized as NSString
        var ids: [Int] = []
        for match in pattern.matches(in: normalized, range: NSRange(location: 0, length: ns.length)) {
            ids += bpe.encodePiece(ns.substring(with: match.range))
        }
        return ids
    }

    /// Lossy UTF-8, like Hugging Face's byte-level decoder.
    func decode(_ ids: [Int]) -> String {
        var bytes: [UInt8] = []
        for id in ids { bytes += bpe.bytes(id) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
