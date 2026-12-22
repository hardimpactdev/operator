import Foundation

/// One decoded Whisper segment, as mlx-audio returns it.
struct Segment {
    var start: Double
    var end: Double
    var text: String
    var tokens: [Int]
    var avgLogprob: Double
    var noSpeechProb: Double
}

/// Port of the former Python worker's whisper_output.py: keep uncertain decoding of Whisper's padded final
/// window out of dictation, and collapse decoding loops.
enum WhisperOutput {
    static let loopCopies = 4  // a phrase this many times in a row is a decoding loop
    static let loopWords = 8  // ignore short emphasis such as "no no no no"
    static let loopPhrase = 20

    static func transcriptionText(_ segments: [Segment], duration: Double) -> String {
        var kept = ""
        for s in segments {
            // Whisper pads the last window to 30 seconds. It can invent text with timestamps
            // beyond the actual recording, even at temperature zero.
            let outside = s.start >= duration || (s.end > duration + 0.5 && s.avgLogprob < -1.0)
            if !outside { kept += s.text }
        }
        return collapseLoops(kept)
    }

    /// Keep one copy of a phrase Whisper repeats until its token limit.
    static func collapseLoops(_ text: String) -> String {
        let s = text.scalars
        let words = Py.split(s)
        // re.sub(r"\W+", "", w.lower())
        let keys = words.map { Py.lower($0).filter(Py.isWord) }
        var out: [Scalars] = []
        var i = 0
        var changed = false
        while i < words.count {
            var matched = false
            let maxN = min(loopPhrase, (words.count - i) / loopCopies)
            if maxN >= 1 {
                for n in 1...maxN {
                    let phrase = Array(keys[i..<(i + n)])
                    var end = i + n
                    while end + n <= keys.count, Array(keys[end..<(end + n)]) == phrase { end += n }
                    if (end - i) / n < loopCopies || end - i < loopWords { continue }
                    // A loop cut off by the token limit ends with a partial copy.
                    while end < words.count, keys[end] == phrase[(end - i) % n] { end += 1 }
                    out += words[i..<(i + n)]
                    i = end
                    changed = true
                    matched = true
                    break
                }
            }
            if !matched {
                out.append(words[i])
                i += 1
            }
        }
        if !changed { return text }
        let joined = Py.rstrip(Py.join(out, " "), ",;")
        return String((s.first.map(Py.isSpace) == true ? " ".scalars : []) + joined)
    }
}
