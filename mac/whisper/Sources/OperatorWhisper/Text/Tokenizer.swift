import Foundation

/// Whisper's GPT-2 style byte-level BPE, read from the model's `tokenizer.json`.
/// Mirrors what the Python worker gets from `transformers` (fast tokenizer):
/// GPT-2 pre-tokenizer regex, no prefix space, byte-level decode with lossy
/// UTF-8. tokenizer_config.json says `clean_up_tokenization_spaces: true`, but
/// transformers 5.x ignores that for BPE tokenizers, so there is no clean-up here either.
final class WhisperTokenizer: TokenCounter {
    private let bpe: ByteLevelBPE
    private let pattern: NSRegularExpression
    var special: [String: Int] { bpe.special }

    // Special ids, resolved by name like HFTokenizerWrapper in mlx-audio.
    let eot: Int
    let sot: Int
    let sotPrev: Int
    let sotLm: Int
    let noSpeech: Int
    let noTimestamps: Int
    let transcribe: Int
    let translate: Int
    let timestampBegin: Int
    /// Language token id -> code, for the 100 languages of large-v3.
    let languageById: [Int: String]
    let languageToId: [String: Int]

    init(directory: URL) throws {
        let bpe = try ByteLevelBPE(directory: directory)
        self.bpe = bpe
        pattern = try NSRegularExpression(
            pattern: #"'s|'t|'re|'ve|'m|'ll|'d| ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+"#)
        eot = try bpe.id("<|endoftext|>")
        sot = try bpe.id("<|startoftranscript|>")
        sotPrev = try bpe.id("<|startofprev|>")
        sotLm = try bpe.id("<|startoflm|>")
        // Whisper v1/v2 vocabularies (tiny … medium) call it <|nocaptions|>.
        noSpeech = try (try? bpe.id("<|nospeech|>")) ?? bpe.id("<|nocaptions|>")
        noTimestamps = try bpe.id("<|notimestamps|>")
        transcribe = try bpe.id("<|transcribe|>")
        translate = try bpe.id("<|translate|>")
        timestampBegin = try bpe.id("<|0.00|>")
        var byId: [Int: String] = [:]
        var toId: [String: Int] = [:]
        // Language tokens sit between <|startoftranscript|> and <|translate|>.
        for tokenId in (sot + 1)..<translate {
            guard let name = bpe.token(tokenId), name.hasPrefix("<|"), name.hasSuffix("|>") else { continue }
            let code = String(name.dropFirst(2).dropLast(2))
            byId[tokenId] = code
            toId[code] = tokenId
        }
        languageById = byId
        languageToId = toId
    }

    // MARK: Encode

    func encode(_ text: String) -> [Int] {
        var ids: [Int] = []
        let ns = text as NSString
        for match in pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            ids += bpe.encodePiece(ns.substring(with: match.range))
        }
        return ids
    }

    func tokenCount(_ text: Scalars) -> Int { encode(String(text)).count }

    // MARK: Decode

    /// Same as `HFTokenizerWrapper.decode(tokens)` in mlx-audio: drop timestamp
    /// tokens, keep other specials as text, lossy UTF-8.
    func decode(_ tokens: [Int]) -> String {
        var bytes: [UInt8] = []
        for t in tokens where t < timestampBegin { bytes += bpe.bytes(t) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// `HFTokenizerWrapper.non_speech_tokens` in mlx-audio.
    var nonSpeechTokens: [Int] {
        let symbolChars = Array("\"#()*+/:;<=>@[\\]^_`{|}~「」『』").map { String($0) }
        let symbols = symbolChars
            + "<< >> <<< >>> -- --- -( -[ (' (\" (( )) ((( ))) [[ ]] {{ }} ♪♪ ♪♪♪".split(separator: " ").map(String.init)
        let miscellaneous = Set("♩♪♫♬♭♮♯".map { String($0) })
        var result: Set<Int> = [encode(" -")[0], encode(" '")[0]]
        for symbol in symbols + Array(miscellaneous) {
            for tokens in [encode(symbol), encode(" " + symbol)] {
                if tokens.count == 1 || miscellaneous.contains(symbol) {
                    result.insert(tokens[0])
                }
            }
        }
        return result.sorted()
    }

    /// `get_suppress_tokens(tokenizer, "-1")` in mlx-audio.
    var suppressTokens: [Int] {
        var result = Set(nonSpeechTokens)
        for t in [transcribe, translate, sot, sotPrev, sotLm, noSpeech] { result.insert(t) }
        return result.sorted()
    }
}
