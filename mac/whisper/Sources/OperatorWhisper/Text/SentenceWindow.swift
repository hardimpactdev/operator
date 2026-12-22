import Foundation

/// Live transcription with Cohere Transcribe: natural sentences
/// and a short wait after the stop. The language is decided live first (SpeechRoute); then each
/// finished sentence is transcribed and cleaned during the recording, and the stop handles only
/// the last one.
///
/// Audio is cut only at real pauses (Silero, at least 1 s: PauseRule.swift). Between them lies the
/// open window. A short gap between sentences (operator-native's SentenceRule) only makes Cohere
/// transcribe the open window again, so it has the context before and punctuates as it would
/// without cuts. A sentence is committed as soon as a pass has the next sentence started after it
/// (Cohere heard the speaker go on and still ended the sentence there); the still-growing last
/// sentence never is. A committed sentence gets the Dictionary term fix and the cleanup model once;
/// the model rewrites only that sentence and reads the cleaned sentences since the last real pause
/// as context (context is prefill, which is cheap; CleanupPrompt keeps its last 60 words).
/// Its text never changes again. Later passes still hear its audio, and only the text after the
/// committed words counts (`Sentences.remainder` aligns them by words). Open sentences are cleaned
/// ahead too; a sentence that later commits (or is new at the stop) with the same text and context
/// uses that result.
///
/// Where a pass ended at a gap exactly after sentences a later pass starts with, that audio
/// position is a known committed sentence end: Cohere ended the sentence there while it heard the
/// speaker go on (a gap inside a sentence does not qualify, so a window never starts mid-sentence).
/// The window starts again at every such end (stop latency: the open window then
/// holds only the last confirmed sentence and what follows; before, it moved only at a Silero pause
/// or past 8 s and was 7–14 s long at the stop). Passes of the old window that ended after the new
/// start keep their text after the dropped sentences, so the next pass can confirm the newest end.
/// Without a known end, the window stays open across a pause; past `limit` it is a full cut. At
/// the stop the window starts at the newest one too and Cohere transcribes the rest once more (not
/// when no speech followed the newest pass): the last sentence, with the one before it as context
/// when its end was not yet confirmed; only new or changed sentences are cleaned, in one call. Pure
/// Swift: the models are behind closures (whisper-checks test it).
enum Sentences {
    /// Splits text into sentences: after `.`, `?`, `!` or `…` (closing quotes and brackets stay
    /// with it) followed by a space and an uppercase letter, a digit or an opening quote, and after
    /// the full-width `。！？`. "e.g. the" and "3.5" stay one sentence.
    static func split(_ text: String) -> [String] {
        let s = Array(text.unicodeScalars)
        var out: [String] = []
        var begin = 0
        func flush(_ end: Int) {
            let piece = Py.strip(String(String.UnicodeScalarView(s[begin..<end])))
            if !piece.isEmpty { out.append(piece) }
            begin = end
        }
        var i = 0
        while i < s.count {
            let c = s[i]
            if "。！？".unicodeScalars.contains(c) {
                var j = i + 1
                while j < s.count, "」』）\"”’".unicodeScalars.contains(s[j]) { j += 1 }
                flush(j)
                i = j
                continue
            }
            if ".?!…".unicodeScalars.contains(c) {
                var j = i + 1
                while j < s.count, ".?!…\"”’)]".unicodeScalars.contains(s[j]) { j += 1 }
                var k = j
                while k < s.count, Py.isSpace(s[k]) { k += 1 }
                if k > j, k < s.count, Py.isUpper(s[k]) || Py.isDigit(s[k]) || "\"“‘(¿¡".unicodeScalars.contains(s[k]) {
                    flush(j)
                    i = k
                    continue
                }
                i = j
                continue
            }
            i += 1
        }
        flush(s.count)
        return out
    }

    /// Joins sentences with natural spacing: one space, none after a full-width stop.
    static func join(_ sentences: [String]) -> String {
        var text = ""
        for sentence in sentences where !sentence.isEmpty {
            if let last = text.unicodeScalars.last, !"。！？」』".unicodeScalars.contains(last) { text += " " }
            text += sentence
        }
        return text
    }

    /// Whether `text` ends a sentence.
    static func ends(_ text: String) -> Bool {
        var scalars = Array(text.unicodeScalars)
        while let last = scalars.last, "\"”’)]」』".unicodeScalars.contains(last) || Py.isSpace(last) { scalars.removeLast() }
        return scalars.last.map { ".?!…。！？".unicodeScalars.contains($0) } ?? false
    }

    /// A word for alignment: lowercase letters and digits only.
    static func key(_ word: Substring) -> String {
        String(String.UnicodeScalarView(word.lowercased().unicodeScalars.filter { Py.isWord($0) && $0 != "_" }))
    }

    /// The text of `pass` after the words of `committed` (both Cohere's text of the same window
    /// start), with the word edit distance of that alignment. The committed words are aligned to
    /// the pass's prefix that matches them best (ties: the length closest to theirs), so a changed
    /// word or comma inside committed text does not shift the rest. A remainder that starts inside
    /// a sentence after committed text that ended one gets a capital letter.
    static func remainder(of pass: String, after committed: String) -> (text: String, distance: Int) {
        let tokens = pass.split(whereSeparator: { $0.isWhitespace })
        guard !committed.isEmpty else { return (tokens.joined(separator: " "), 0) }
        // Pass words that have letters or digits, with their token index.
        let indexed = tokens.enumerated().map { (index: $0.offset, key: key($0.element)) }.filter { !$0.key.isEmpty }
        let words = indexed.map(\.key)
        let done = committed.split(whereSeparator: { $0.isWhitespace }).map(key).filter { !$0.isEmpty }
        let n = done.count, m = words.count
        guard n > 0 else { return (tokens.joined(separator: " "), 0) }
        // Edit distance of all committed words against each prefix of the pass.
        var row = Array(0...m)
        for i in 1...n {
            var next = [i] + [Int](repeating: 0, count: m)
            for j in stride(from: 1, through: m, by: 1) {
                next[j] = min(row[j] + 1, next[j - 1] + 1, row[j - 1] + (done[i - 1] == words[j - 1] ? 0 : 1))
            }
            row = next
        }
        var best = 0
        for j in 0...m where row[j] < row[best] || (row[j] == row[best] && abs(j - n) < abs(best - n)) { best = j }
        guard best < m else { return ("", row[best]) }
        // From the token after the last aligned word (punctuation-only tokens before it stay with it).
        let from = best == 0 ? 0 : indexed[best - 1].index + 1
        var text = tokens[from...].joined(separator: " ")
        if ends(committed), let first = text.unicodeScalars.first, first.properties.isLowercase {
            text = first.properties.uppercaseMapping + String(text.unicodeScalars.dropFirst())
        }
        return (text, row[best])
    }

    /// `earlier` (finished sentences heard before) followed by what `later` has after them, when
    /// `later` ends a sentence after the same words (at most one word in eight differs, and the
    /// same last word); else nil. The last word must match: words said after the newest pass that
    /// Cohere joined to its last sentence ("…a timeout before lunch.") are new, not a difference.
    static func keep(_ earlier: [String], in later: [String]) -> [String]? {
        guard let last = earlier.last, ends(last) else { return nil }
        func words(_ s: [String]) -> [String] { s.flatMap { $0.split(whereSeparator: { $0.isWhitespace }).map(key) }.filter { !$0.isEmpty } }
        let target = words(earlier)
        let tolerance = max(1, target.count / 8)
        var best: (index: Int, distance: Int)?
        for j in stride(from: 1, through: later.count, by: 1) {
            let heard = words(Array(later[..<j]))
            guard abs(heard.count - target.count) <= tolerance, heard.last == target.last else { continue }
            var row = Array(0...heard.count)
            for a in target {
                var next = [row[0] + 1] + [Int](repeating: 0, count: heard.count)
                for (i, b) in heard.enumerated() { next[i + 1] = min(row[i + 1] + 1, next[i] + 1, row[i] + (a == b ? 0 : 1)) }
                row = next
            }
            if row[heard.count] <= tolerance, row[heard.count] < best?.distance ?? .max { best = (j, row[heard.count]) }
        }
        guard let best else { return nil }
        return earlier + later[best.index...]
    }

    /// Whether an alignment is close enough to trust: at most one word in eight differs.
    static func aligned(_ distance: Int, committed: String) -> Bool {
        distance <= max(1, committed.split(whereSeparator: { $0.isWhitespace }).count / 8)
    }
}

/// Passes the worker runs itself (stop latency, 2026-10-02). operator-native's gap hints came every
/// 2–18 s in continuous speech; without one, no pass ends near the newest sentence end, the window
/// cannot start again, and the stop re-heard up to 19 s. So when the audio after the newest pass
/// holds `speech` seconds of speech and the work queue has nothing waiting or running, the worker
/// runs a pass on the open window itself: the same `SentenceWindow.update` as a sentence hint, cut
/// at the quietest 100 ms of the newest second. Whether the window may start again is still decided
/// only by a confirmed sentence end (a later pass going on after it, or `locateEnd`'s two checks).
enum SelfPass {
    /// Speech (SpeechActivity's measure) after the newest pass that makes a pass due.
    /// `OPERATOR_SELF_PASS=<s>|off` (measurements).
    static let standardSpeech = 4.0
    /// The trigger is checked at most once per this many new samples (0.25 s).
    static let step = SentenceWindow.rate / 4
    /// The cut lies in the newest second of the recording.
    static let look = SentenceWindow.rate

    /// Whether a pass is due at `count` samples: at least `speech` seconds of audio and of speech
    /// (`heard`, measured only when the audio is long enough) after `end` (the newest pass), and a
    /// step since the last check at `checked`.
    static func due(count: Int, end: Int, checked: Int, speech: Double, heard: () -> Double) -> Bool {
        guard count - checked >= step, Double(count - end) >= speech * Double(SentenceWindow.rate) else { return false }
        return heard() >= speech
    }

    enum Work { case draft, pass }

    /// Offer one earlier local draft without postponing a regular pass
    /// when a large packet crosses both thresholds at once.
    static func work(count: Int, end: Int, checked: Int, speech: Double, prepared: Bool,
                     heard: () -> Double) -> Work? {
        let minimum = !prepared && speech == standardSpeech ? speech / 2 : speech
        var seconds = 0.0
        guard due(count: count, end: end, checked: checked, speech: minimum, heard: {
            seconds = heard()
            return seconds
        }) else { return nil }
        return seconds < speech ? .draft : .pass
    }

    /// The cut for a recording of `count` samples whose newest samples are `tail`: the middle of
    /// the quietest 100 ms there, so a word is rarely split.
    static func cut(_ tail: [Int16], count: Int) -> Int {
        count - tail.count + SentenceWindow.quietest(tail)
    }
}

/// Tail preparation: the stop's work, done in the silence before the stop.
///
/// The maintainer's stops follow 0.42 s of silence (median), but a pass needs a gap hint (2 s since the last
/// cut) or 4 s of new speech, so most stops ran Cohere and the cleanup model after the stop. A tail
/// pass runs when the recording has been silent for `silence` seconds after new speech. It does
/// what the stop would do if it came now, and it is disposable: it commits nothing, moves no
/// window and ends when the stop, other work or new speech arrives.
///
/// Lossless: the stop still transcribes the exact final audio. The tail pass leaves Cohere's
/// tokens (the stop verifies them in the decoder) and the cleanup call's result; a stop that makes
/// the same call (the same words, the same context, the same settings) takes that result.
///
/// `OPERATOR_TAIL_PREP=off` disables it (measurements); `OPERATOR_TAIL_SILENCE=<s>` sets the silence.
enum TailPrep {
    static let enabled = ProcessInfo.processInfo.environment["OPERATOR_TAIL_PREP"] != "off"
    static let silence = ProcessInfo.processInfo.environment["OPERATOR_TAIL_SILENCE"].flatMap(Double.init) ?? 0.2
    /// New speech before the silence that makes a tail pass worth running, and after a tail pass
    /// started that makes it stale.
    static let minSpeech = 0.1
    /// Frames above the threshold a silence may hold: three of four of the maintainer's silent tails hold a
    /// click or a breath of about 40 ms.
    static let stray = 1

    /// The speech threshold for `levels` (20 ms frames, SpeechActivity's measure).
    static func threshold(_ levels: [Double]) -> Double {
        max(SpeechActivity.minimumLevel, SpeechActivity.floorRatio * SpeechActivity.percentile(levels, 10))
    }

    /// Whether a tail pass is due: the newest `silence` seconds of `levels` are at or below
    /// `threshold` (but for `stray` frames, never the newest), and at least `minSpeech` of frames
    /// above it lie between `prepared` (the frame count at the last tail pass) and that silence.
    /// Returns the frame where the silence began.
    static func due(levels: [Double], threshold: Double, prepared: Int, silence: Double) -> Int? {
        let need = max(1, Int((silence * 50).rounded()))
        guard let newest = levels.last, newest <= threshold else { return nil }
        // Back from the newest frame, over at most `stray` loud frames; the silence starts quiet.
        var onset = levels.count, loud = 0
        while onset > 0 {
            if levels[onset - 1] > threshold {
                if loud == stray { break }
                loud += 1
            }
            onset -= 1
        }
        while onset < levels.count, levels[onset] > threshold { onset += 1 }
        guard levels.count - onset >= need, onset > prepared else { return nil }
        let speech = levels[prepared..<onset].reduce(0) { $1 > threshold ? $0 + 1 : $0 }
        return Double(speech) / 50 >= minSpeech ? onset : nil
    }

    /// Everything a cleanup call reads besides the sentence and its context: the request's
    /// settings (the Dictionary words with their notes and sounds-like variants, the screen
    /// context, the app with its window title, layout), the language Cohere heard and the one
    /// "auto" has settled on so far, and the cleanup model (`cleaner`: its load count and modes).
    /// A tail pass's cleanup counts at the stop only when this is the same (`tailSettings`).
    static let settingsFields = ["model", "language", "postProcessing", "cleanupEnabled", "termFix", "alternatives", "dictionary",
                                 "dictionaryDetails", "context", "app", "appTerms", "layout"]

    static func settings(_ request: [String: Any], spoken: String, detected: String?, cleaner: [Int]) -> String {
        var settings: [String: Any] = request.filter { settingsFields.contains($0.key) }
        settings["spoken"] = spoken
        settings["detected"] = detected ?? ""
        settings["cleaner"] = cleaner
        let data = try? JSONSerialization.data(withJSONObject: settings, options: [.sortedKeys])
        // Settings that cannot be compared never match.
        return data.map { String(decoding: $0, as: UTF8.self) } ?? UUID().uuidString
    }

    /// Whether the speaker went on after a tail pass that started at frame `prepared`.
    static func resumed(levels: [Double], threshold: Double, prepared: Int) -> Bool {
        guard prepared < levels.count else { return false }
        return Double(levels[prepared...].reduce(0) { $1 > threshold ? $0 + 1 : $0 }) / 50 >= minSpeech
    }
}

/// The stop requests tail passes prepare for, by dictation (`prepareTail`). Each one stored gets a
/// new token: a tail pass is scheduled with the token it saw and runs only while that is still the
/// dictation's (`valid`), so a pass scheduled before a cancel or a newer request never starts.
/// A cancelled or finished dictation takes no request again. Disabled (`OPERATOR_TAIL_PREP=off`),
/// nothing is stored.
struct TailRequests {
    let enabled: Bool
    private(set) var requests: [String: (request: [String: Any], token: Int)] = [:]
    private var ended: [String] = []
    private var next = 0

    init(enabled: Bool = TailPrep.enabled) { self.enabled = enabled }

    var isEmpty: Bool { requests.isEmpty }

    /// Stores the dictation's request. `live`: the recordings the worker holds; past `limit`
    /// requests, those of other recordings go (an app that restarted never stopped them).
    @discardableResult
    mutating func store(_ id: String, _ request: [String: Any], live: Set<String> = [], limit: Int = 4) -> Int? {
        guard enabled, !id.isEmpty, !ended.contains(id) else { return nil }
        next += 1
        requests[id] = (request, next)
        if requests.count > limit { requests = requests.filter { $0.key == id || live.contains($0.key) } }
        return next
    }

    func request(_ id: String) -> (request: [String: Any], token: Int)? { requests[id] }

    func valid(_ id: String, token: Int) -> Bool { requests[id]?.token == token }

    /// The dictation was cancelled, or its stop is done.
    mutating func end(_ id: String) {
        requests[id] = nil
        ended = Array((ended.filter { $0 != id } + [id]).suffix(16))
    }
}

final class SentenceWindow {
    static let rate = 16000
    /// A window longer than this moves its start to the newest committed sentence end with a known
    /// position: 0, at every one. Cohere's time grows with
    /// the window (on a Mac mini M4, 0.027 s per second of audio), and the stop transcribes the open window
    /// once more. `OPERATOR_WINDOW_ROLL=8` restores the former 8 s (measurements).
    static let standardRoll = 0
    var rollAfter = SentenceWindow.standardRoll
    /// Whether a committed sentence end without a known position is looked for in the audio
    /// (`locateEnd`; `OPERATOR_LOCATE_END=off` for measurements).
    var locate = true
    struct BoundaryStopped: Error {}
    /// Whether the window keeps one confirmed sentence before its open text as context for Cohere
    /// (its text is dropped by alignment): `OPERATOR_WINDOW_OVERLAP=1` (measurements).
    var overlap = false
    /// Whether a Silero pause without a known sentence end is a full cut (`OPERATOR_PAUSE_CUT=1`,
    /// measurements). Off (a pause inside a phrase got a period): the part before
    /// the pause, transcribed alone, ended with a full stop ("tester of your. Bad code."); the
    /// window now stays open, so Cohere hears the words after the pause and decides
    ///.
    var pauseCuts = false
    /// Past this without such a position, the gap becomes a hard cut (Cohere hears at most 30 s at once).
    static let limit = 30 * rate

    /// One committed sentence (or, at the stop, the new sentences together): Cohere's text, the
    /// stripped text, and the cleanup model's outcome when post-processing is on.
    struct Sentence {
        var raw: String
        var text: String
        var outcome: PostOutcome?
        /// The text to paste: the cleaned text, else Cohere's.
        var final: String { outcome?.text ?? text }
    }

    /// Term fix and cleanup of `raw`, given the cleaned sentences before it since the last hard
    /// cut; `stop`: the call after the stop (the short limit).
    typealias Settle = (_ raw: String, _ context: [String], _ stop: Bool) -> Sentence
    /// Cohere's text of `[start, end)` of the recording (no term fix, no filler rules); "" for silence.
    typealias Transcribe = (_ samples: [Int16]) throws -> String

    /// Counts for `/status` and measurements.
    struct Stats {
        var passes = 0
        /// Full cuts: a Silero pause (or the 30 s limit) without a committed sentence end to start at.
        var cuts = 0
        /// Window starts moved to a committed sentence end (at a Silero pause or past `rollAfter`).
        var rolls = 0
        /// Cleanup calls during the recording: for committed sentences and ahead for open ones.
        var settled = 0
        var drafts = 0
        /// Sentences whose cleanup was done ahead and used.
        var reused = 0
        /// The stop used the newest pass's text (no speech after it).
        var reusedPass = false
        /// Sentence ends found in the audio and confirmed (`locateEnd`), and tries that failed.
        var located = 0
        var unconfirmed = 0
        /// Sentences of the newest pass the stop kept (`Sentences.keep`).
        var keptOpen = 0
        /// Passes the worker ran itself (`SelfPass`), and the time all passes and the self passes
        /// took during the recording (Cohere, located ends, cleanup ahead: the live GPU work).
        var selfPasses = 0
        var liveSeconds = 0.0
        var selfSeconds = 0.0
        /// Tail passes (`TailPrep`): started, stopped early, the cleanup calls they made, their time.
        var tailPasses = 0
        var tailStopped = 0
        var tailCleaned = 0
        var tailSeconds = 0.0
    }

    /// A tail with less speech than this is never transcribed alone after a full cut: Cohere
    /// writes "Thank you." for a breath.
    static let minTailSpeech = 1.0
    /// Audio after the newest pass with less speech than this (SpeechActivity's measure) adds nothing.
    static let noSpeech = 0.1
    /// operator-native's Silero chunk (PauseSettings.chunk), in samples.
    static let sileroChunk = 4096

    private(set) var key: [String]?
    private var requestId: String?
    /// Where the open window starts (a cut or a roll), in samples.
    private(set) var start = 0
    /// Every committed sentence of the dictation, in order.
    private(set) var committed: [Sentence] = []
    /// How many of the last `committed` sentences lie in the open window (its text starts with them).
    private(set) var inWindow = 0
    /// The first committed sentence after the last real pause (rolls keep it), and where a pause
    /// that rolled the window falls: the sentence index after it, applied once that many are committed.
    private(set) var segment = 0
    private var pauseAt: Int?
    /// Each pass of the open window: where it ended (a gap) and Cohere's whole text.
    private var passes: [(end: Int, text: String)] = []
    /// Committed sentence ends with a known position: the sample and how many window sentences precede it.
    private var known: [(sample: Int, count: Int)] = []
    /// The window before the last full cut: its start and how many sentences it committed.
    private var previous: (start: Int, count: Int)?
    /// The newest pass's open sentences (after the committed ones) and where its audio ended: when
    /// no speech follows, the stop uses them instead of transcribing again.
    private var lastOpen: (end: Int, sentences: [String])?
    /// Cleanup done ahead for open sentences, by their text and context: a sentence that is
    /// committed later (or is new at the stop) unchanged uses it, so the stop cleans only what changed.
    private var drafts: [[String]: Sentence] = [:]
    /// Cleanup calls a tail pass made, by text and context. Kept apart from `drafts`: the stop takes
    /// every finished sentence that has a draft and cleans the rest in one call, so a tail pass's
    /// result may only stand for that same call at the stop, never add a sentence to the ones with
    /// a draft (cleaned alone, a sentence can come out differently than cleaned with the next one).
    private var tailDrafts: [[String]: Sentence] = [:]
    // Pause audio is append-only. Retain one copy of the open PCM, not a
    // separate growing prefix for every boundary probe. Check the samples
    // too, since Stop can supply a replacement recording.
    private var pcm: [Int16] = []
    private var recognized: [Range<Int>: String] = [:]
    var previousTokens: [[Int]] = []
    /// The newest tail pass (`TailPrep`): where its audio started (where the stop's starts), the
    /// stop's new sentences as it heard them, and Cohere's tokens (a window that starts again at
    /// the stop forgets its own).
    struct Tail {
        var from: Int
        var fresh: [String]
        var tokens: [[Int]]
    }
    private(set) var tail: Tail?
    /// The settings the tail passes' cleanup ran with (the worker's digest of everything a cleanup
    /// call reads besides the sentence and its context). Other settings: their results are dropped.
    private var tailSettings: String?

    func recognize(_ samples: [Int16], from: Int, transcribe: Transcribe) throws -> String {
        guard from >= start, from - start <= pcm.count else { return try transcribe(samples) }
        let offset = from - start
        let overlap = min(samples.count, pcm.count - offset)
        if !pcm[offset..<(offset + overlap)].elementsEqual(samples.prefix(overlap)) {
            recognized.removeAll()
            previousTokens = []
            pcm.removeSubrange(offset...)
        }
        let range = from..<(from + samples.count)
        if let text = recognized[range] { return text }
        let text = try transcribe(samples)
        pcm.append(contentsOf: samples.dropFirst(pcm.count - offset))
        recognized[range] = text
        return text
    }

    private(set) var stats = Stats()

    func clear() {
        key = nil
        requestId = nil
        start = 0
        committed = []
        inWindow = 0
        segment = 0
        pauseAt = nil
        passes = []
        known = []
        previous = nil
        lastOpen = nil
        drafts = [:]
        tailDrafts = [:]
        pcm = []
        recognized = [:]
        previousTokens = []
        tail = nil
        tailSettings = nil
        stats = Stats()
    }

    func belongs(to requestId: Any?) -> Bool { key != nil && self.requestId == requestId as? String }

    /// Whether a tail pass for `request` may use the window: it is free, or holds this dictation
    /// with this request. The worker asks before it builds anything for the pass.
    func accepts(tail request: [String: Any]) -> Bool {
        guard let identity = try? PauseCache.identity(request) else { return false }
        return key == nil || key == identity
    }

    /// Where the newest pass ended (or the window start, when later): the self-pass trigger counts
    /// the speech after it.
    var passEnd: Int { max(start, lastOpen?.end ?? 0) }

    /// Words so far, for a live preview. Committed sentences use their cleaned text. An open
    /// sentence uses its cleaned draft when one exists; it can still change on the next pass.
    var preview: String {
        let finals = committed.map(\.final)
        var from = segment
        if let pauseAt, pauseAt <= committed.count { from = max(segment, pauseAt) }
        var before = Array(finals.dropFirst(from))
        var parts = finals
        for (index, sentence) in (lastOpen?.sentences ?? []).enumerated() {
            if let pauseAt, committed.count + index == pauseAt { before = [] }
            let shown = drafts[SentenceWindow.draftKey(sentence, before)]?.final ?? sentence
            if !shown.isEmpty { parts.append(shown) }
            before.append(shown)
        }
        return Sentences.join(parts)
    }

    /// The window's committed text (Cohere's words), for alignment.
    private var windowText: String { Sentences.join(committed.suffix(inWindow).map(\.raw)) }

    /// The cleaned sentences since the last real pause: a sentence's context (reading it applies a
    /// pending pause once the sentences before it are committed).
    private var context: [String] {
        if let pauseAt, pauseAt <= committed.count {
            segment = max(segment, pauseAt)
            self.pauseAt = nil
        }
        return committed[segment...].map(\.final)
    }

    private static func draftKey(_ raw: String, _ context: [String]) -> [String] { [raw] + context }

    private func settled(_ raw: String, stop: Bool, settle: Settle) -> Sentence {
        let before = context
        let key = SentenceWindow.draftKey(raw, before)
        // Only the stop takes a tail pass's result: it checked the settings (`finish`).
        if let sentence = drafts[key] ?? (stop ? tailDrafts[key] : nil) {
            stats.reused += 1
            return sentence
        }
        let sentence = settle(raw, before, stop)
        drafts[key] = sentence
        if !stop { stats.settled += 1 }
        return sentence
    }

    private func commit(_ raws: [String], settle: Settle) {
        for raw in raws {
            committed.append(settled(raw, stop: false, settle: settle))
            inWindow += 1
        }
    }

    private func reset(to sample: Int) {
        pcm = Array(pcm.dropFirst(sample - start))
        recognized = recognized.filter { $0.key.lowerBound >= sample }
        previousTokens = []
        start = sample
        inWindow = 0
        passes = []
        known = []
    }

    /// The window starts again at a known committed sentence end. Passes that ended after it keep
    /// their text after the dropped sentences (as Cohere would write it from there), so a later
    /// pass can still confirm where they ended; later known ends keep their place.
    private func roll(to target: (sample: Int, count: Int)) {
        var end = target
        if overlap {
            // One confirmed sentence of context stays: the window starts at the known end before
            // `target`, and `target` stays known for the next roll.
            if !known.contains(where: { $0.sample == target.sample }) {
                known.append(target)
                known.sort { $0.sample < $1.sample }
            }
            guard let lead = known.last(where: { $0.sample < target.sample && $0.count < target.count && $0.sample > start }) else { return }
            end = lead
        }
        let dropped = Sentences.join(committed.suffix(inWindow).prefix(end.count).map(\.raw))
        let kept: [(end: Int, text: String)] = passes.compactMap { pass in
            guard pass.end > end.sample else { return nil }
            let (text, distance) = Sentences.remainder(of: pass.text, after: dropped)
            return Sentences.aligned(distance, committed: dropped) ? (pass.end, text) : nil
        }
        let later = known.filter { $0.sample > end.sample }.map { (sample: $0.sample, count: $0.count - end.count) }
        let keep = inWindow - end.count
        reset(to: end.sample)
        inWindow = keep
        passes = kept
        known = later
        stats.rolls += 1
    }

    /// A hint during the recording: operator-native found a gap (`hard`: a Silero pause of at least
    /// 1 s) with `cut` inside it, when its audio clock was at `end`. Transcribes the open window up
    /// to `cut`, commits what is stable and cleans the open sentences ahead (`ahead`). At a Silero
    /// pause the window starts again at the newest committed sentence end with a known position,
    /// so the sentence before the pause is still heard with what follows (no seam); without one
    /// the window stays open (a full cut only with `pauseCuts` or past `limit`). `interrupted`: the
    /// stop arrived (commit nothing more; the stop takes the rest).
    /// `own`: a pass the worker scheduled itself (`SelfPass`), handled exactly as a sentence hint.
    func update(_ request: [String: Any], cut: Int, end: Int, hard: Bool, read: SampleSource, transcribe: Transcribe,
                settle: Settle, ahead: Bool = true, own: Bool = false, interrupted: () -> Bool = { false },
                boundaryTranscribe: Transcribe? = nil) throws {
        let key = try PauseCache.identity(request)
        if key != self.key {
            clear()
            self.key = key
            requestId = request["requestId"] as? String
        }
        guard cut > start, cut <= end else { return }
        let began = ProcessInfo.processInfo.systemUptime
        defer {
            let seconds = ProcessInfo.processInfo.systemUptime - began
            stats.liveSeconds += seconds
            if own { stats.selfPasses += 1; stats.selfSeconds += seconds }
        }
        // A Silero pause after less than 4 s of the window is only a refresh.
        let pause = hard && end - start >= Pause.minPart
        let raw = try recognize(read(start, cut), from: start, transcribe: transcribe)
        stats.passes += 1
        let window = windowText
        let (rest, distance) = Sentences.remainder(of: raw, after: window)
        let current = Sentences.split(rest)
        var stable = 0
        if Sentences.aligned(distance, committed: window) {
            // Every sentence the next one has started after (one pass is enough).
            stable = max(0, current.count - 1)
            // Where an earlier pass ended exactly after sentences this one starts with, that
            // position is a committed sentence end the window can start at.
            for pass in passes {
                let (earlier, d) = Sentences.remainder(of: pass.text, after: window)
                guard Sentences.aligned(d, committed: window) else { continue }
                let before = Sentences.split(earlier)
                var same = 0
                while same < before.count, same < current.count - 1, before[same] == current[same] { same += 1 }
                if same == before.count, same > 0, !known.contains(where: { $0.sample == pass.end }) {
                    known.append((pass.end, inWindow + same))
                }
            }
        }
        // The stop arrived: commit nothing more, but its text can still stand at the stop.
        if interrupted() {
            lastOpen = (cut, current)
            return
        }
        commit(Array(current[..<stable]), settle: settle)
        let open = Array(current[stable...])
        lastOpen = (cut, open)
        // The last few passes are enough to agree with.
        passes = Array((passes + [(cut, raw)]).suffix(4))
        if pause || cut - start > rollAfter {
            if let end = known.last(where: { $0.count <= inWindow && $0.sample > start }) {
                roll(to: end)
                // The open sentences lie before the pause: the context starts again after them.
                if pause { pauseAt = committed.count + open.count }
            } else if (pause && pauseCuts) || cut - start >= SentenceWindow.limit {
                // No sentence end to start at: everything up to the cut is final, the last sentence too.
                commit(open, settle: settle)
                lastOpen = (cut, [])
                previous = (start, inWindow)
                reset(to: cut)
                segment = committed.count
                stats.cuts += 1
                return
            }
        }
        // Committed sentences still in the window: their end has no known position (no pass ended
        // there), usually because no gap hint came between them. Find it in the audio.
        if locate, inWindow > 0, !open.isEmpty, !known.contains(where: { $0.count == inWindow }), !interrupted() {
            do {
                try locateEnd(cut: cut, open: open, read: read,
                              transcribe: { samples in
                                  if let boundaryTranscribe { return try boundaryTranscribe(samples) }
                                  return try transcribe(samples)
                              },
                              interrupted: interrupted)
            } catch is BoundaryStopped {
                // Optional boundary evidence only; leave the window and finalization intact.
            }
        }
        guard ahead else { return }
        var before = context
        for (index, sentence) in open.enumerated() where Sentences.ends(sentence) {
            if interrupted() { return }
            // An open sentence after a pause reads only what follows the pause.
            if let pauseAt, committed.count + index == pauseAt { before = [] }
            let key = SentenceWindow.draftKey(sentence, before)
            if drafts[key] == nil {
                drafts[key] = settle(sentence, before, false)
                stats.drafts += 1
            }
            before.append(drafts[key]!.final)
        }
    }

    /// The end of the window's committed sentences, found in the audio: the quietest 100 ms near
    /// where their share of the letters puts it (within 1.5 s), confirmed by Cohere on both sides:
    /// the audio before it must give exactly the committed words, ending a sentence, and the audio
    /// after it (heard without context) exactly the open words. Then the window starts there.
    /// Anything else (a word cut, a sentence split differently) leaves the window as it is.
    private func locateEnd(cut: Int, open: [String], read: SampleSource, transcribe: Transcribe, interrupted: () -> Bool) throws {
        let committedText = windowText, openText = Sentences.join(open)
        func letters(_ s: String) -> Int { s.unicodeScalars.filter { Py.isWord($0) }.count }
        let total = letters(committedText) + letters(openText)
        guard total > 0 else { return }
        let estimate = start + Int(Double(cut - start) * Double(letters(committedText)) / Double(total))
        let radius = 3 * SentenceWindow.rate / 2, margin = SentenceWindow.rate / 2
        let low = max(start + margin, estimate - radius), high = min(cut - margin, estimate + radius)
        guard high - low >= SentenceWindow.rate / 5 else { return }
        let point = low + SentenceWindow.quietest(try read(low, high))
        func words(_ s: String) -> [String] { s.split(whereSeparator: { $0.isWhitespace }).map(Sentences.key).filter { !$0.isEmpty } }
        guard !interrupted() else { return }
        let left = try recognize(read(start, point), from: start, transcribe: transcribe)
        guard !interrupted() else { return }
        guard Sentences.ends(left), words(left) == words(committedText) else { stats.unconfirmed += 1; return }
        let right = try recognize(read(point, cut), from: point, transcribe: transcribe)
        guard !interrupted() else { return }
        guard words(right) == words(openText) else { stats.unconfirmed += 1; return }
        roll(to: (point, inWindow))
        // The newest pass as Cohere writes it from the new start: a later pass confirms its end.
        if start == point { passes = [(cut, right)] }
        stats.located += 1
    }

    /// A tail pass (`TailPrep`): what the stop would do if it came now, without changing the
    /// dictation. Transcribes the audio the stop would transcribe (from the newest known sentence
    /// end, up to `cut`) and makes the stop's cleanup calls, with the stop's own keys and context,
    /// into `tailDrafts`. Nothing is committed, no pass is recorded and the window does not move: a
    /// later hint, self pass or stop behaves as if this pass never ran, except that the same audio
    /// and the same cleanup call are not computed again. `settings`: see `tailSettings`. `heard`:
    /// seconds of speech after a sample, in the recording so far. `settle`: nil when a cleanup call
    /// cannot be made ahead (it would change the dictation's edits). `interrupted`: the stop, other
    /// work or new speech arrived; a model call ended by it leaves nothing behind. A window that
    /// holds another dictation, or this one with another request, is left alone.
    func prepareTail(_ request: [String: Any], cut: Int, settings: String, read: SampleSource, transcribe: Transcribe,
                     settle: Settle?, seen: (String) -> Bool = { _ in false }, heard: (_ from: Int) -> Double,
                     interrupted: () -> Bool) throws {
        let key = try PauseCache.identity(request)
        guard self.key == nil || self.key == key else { return }
        if self.key == nil {
            clear()
            self.key = key
            requestId = request["requestId"] as? String
        }
        if tailSettings != settings {
            tailDrafts = [:]
            tailSettings = settings
        }
        // The stop starts at the newest known sentence end. With `overlap` it keeps another
        // sentence, and a tail after a full cut is joined to the window before: both are left to the stop.
        let target = overlap ? nil : known.last(where: { $0.count <= inWindow && $0.sample > start })
        guard !overlap, !(inWindow == 0 && previous != nil) else { return }
        let from = target?.sample ?? start
        guard cut > from else { return }
        let began = ProcessInfo.processInfo.systemUptime
        stats.tailPasses += 1
        defer { stats.tailSeconds += ProcessInfo.processInfo.systemUptime - began }
        let kept = inWindow - (target?.count ?? 0)
        var fresh: [String]
        if let lastOpen, heard(lastOpen.end) < SentenceWindow.noSpeech {
            // No speech after the newest pass: the stop takes its text (`reusedPass`).
            fresh = lastOpen.sentences
        } else {
            let window = Sentences.join(committed.suffix(kept).map(\.raw))
            let raw: String
            do {
                raw = try recognize(read(from, cut), from: from, transcribe: transcribe)
            } catch is BoundaryStopped {
                stats.tailStopped += 1
                return
            }
            fresh = Sentences.split(Sentences.remainder(of: raw, after: window).text)
            if let lastOpen, let keptOpen = Sentences.keep(lastOpen.sentences, in: fresh) { fresh = keptOpen }
        }
        tail = Tail(from: from, fresh: fresh, tokens: previousTokens)
        guard let settle else { return }
        // The stop's cleanup plan (`finish`), on a copy of the cleaned sentences.
        var finals = committed.map(\.final)
        var from0 = segment, pause = pauseAt
        func context() -> [String] {
            if let at = pause, at <= finals.count { from0 = max(from0, at); pause = nil }
            return Array(finals[from0...])
        }
        var ready = 0
        while ready < fresh.count, let draft = drafts[SentenceWindow.draftKey(fresh[ready], context())] {
            finals.append(draft.final)
            ready += 1
        }
        func prepare(_ raw: String) -> Bool {
            let before = context()
            let key = SentenceWindow.draftKey(raw, before)
            if let draft = drafts[key] ?? tailDrafts[key] { finals.append(draft.final); return true }
            guard !interrupted() else { return false }
            let sentence = settle(raw, before, true)
            // A call stopped early or failed returns its input: never a result to keep.
            if let status = sentence.outcome?.status, status == .timeout || status == .skipped { return false }
            tailDrafts[key] = sentence
            stats.tailCleaned += 1
            finals.append(sentence.final)
            return true
        }
        var unseen: [String] = []
        for sentence in fresh[ready...] {
            guard seen(sentence) else { unseen.append(sentence); continue }
            if !unseen.isEmpty {
                guard prepare(Sentences.join(unseen)) else { stats.tailStopped += 1; return }
                unseen = []
            }
            guard prepare(sentence) else { stats.tailStopped += 1; return }
        }
        if !unseen.isEmpty, !prepare(Sentences.join(unseen)) { stats.tailStopped += 1 }
    }

    /// The middle of the quietest 100 ms of `samples` (20 ms frames), as an offset.
    static func quietest(_ samples: [Int16]) -> Int {
        let frame = 320, span = 5
        let energies = stride(from: 0, to: samples.count - frame + 1, by: frame).map { offset in
            samples[offset..<(offset + frame)].reduce(0.0) { $0 + Double($1) * Double($1) }
        }
        guard energies.count > span else { return samples.count / 2 }
        var best = 0, bestSum = Double.infinity, sum = energies[0..<span].reduce(0, +)
        for i in 0...(energies.count - span) {
            if i > 0 { sum += energies[i + span - 1] - energies[i - 1] }
            if sum < bestSum { bestSum = sum; best = i }
        }
        return (best * frame) + span * frame / 2
    }

    /// At the stop: the committed sentences, then the open window's new sentences. New sentences
    /// cleaned ahead unchanged (same text, same context) keep that; the rest is cleaned in one call
    /// (`stop: true`, the short limit). `speechEnd`: where Silero last heard speech; none after the
    /// window start (and no energy where Silero cannot judge) means the rest is silence and is not
    /// transcribed. A tail with under `minTailSpeech` after a full cut is transcribed together with
    /// the window before it. A request that does not match the prepared dictation starts from the
    /// recording's beginning. `speech`: seconds of speech after a sample of the recording (default:
    /// SpeechActivity against the whole recording's floor). `stop`: the index of the first sentence
    /// cleaned after the stop.
    /// `tailSettings`: the settings this stop cleans with; a tail pass's results count only for the same.
    func finish(_ request: [String: Any], read: SampleSource, transcribe: Transcribe, settle: Settle,
                seen: (String) -> Bool = { _ in false }, speech: ((_ from: Int) -> Double)? = nil,
                tailSettings settings: String? = nil) throws
        -> (sentences: [Sentence], stop: Int, stats: [String: Any])
    {
        if (try? PauseCache.identity(request)) != key { clear() }
        if settings == nil || settings != tailSettings { tailDrafts = [:] }
        // The stop transcribes from the newest committed sentence end with a known position: only
        // the open sentences (at the stop only the last sentence).
        if let end = known.last(where: { $0.count <= inWindow && $0.sample > start }) { roll(to: end) }
        // A tail pass heard this audio from the same start: its tokens are the stop's draft.
        if let heardTail = self.tail, heardTail.from == start, previousTokens.isEmpty { previousTokens = heardTail.tokens }
        var from = start
        var window = windowText
        var tail = try read(start, nil)
        let total = start + tail.count
        // Speech after a sample, against the whole recording's noise floor: a slice alone (the
        // last words after a pass, no silence in it) has its floor inside the speech and counted
        // almost nothing.
        let heard = try speech ?? SpeechActivity.speechAfter(try read(0, nil).map { Float($0) / 32768 })
        // Silero's `speechEnd` misses words right before the stop: it never scores the last partial
        // 256 ms chunk, and the chunk before it may hold only a word's onset (below 0.5). A tail
        // counts as silent only when the energy there agrees (a breath earlier in a long silent
        // tail stays skipped).
        let unscored = max(start, (total / SentenceWindow.sileroChunk - 1) * SentenceWindow.sileroChunk)
        let silentTail = ((request["speechEnd"] as? NSNumber).map { $0.intValue <= start } ?? false)
            && heard(unscored) < SentenceWindow.noSpeech
        let afterPass = lastOpen.map { heard($0.end) }
        var joined = false
        var fresh: [String] = []
        var transcribeSeconds = 0.0
        let prepared = self.tail.flatMap { $0.from == start ? $0 : nil }
        var tailMatch: Bool?
        if let lastOpen, let afterPass, afterPass < SentenceWindow.noSpeech {
            // No speech after the newest pass (it ended in the silence before the stop): its text stands.
            fresh = lastOpen.sentences
            stats.reusedPass = true
        } else if !tail.isEmpty && !silentTail {
            if inWindow == 0, let previous, heard(start) < SentenceWindow.minTailSpeech {
                // Never alone: with the window before the full cut.
                from = previous.start
                window = Sentences.join(committed[(segment - previous.count)..<segment].map(\.raw))
                tail = try read(from, nil)
                joined = true
            }
            let began = ProcessInfo.processInfo.systemUptime
            let raw = try recognize(tail, from: from, transcribe: transcribe)
            transcribeSeconds = ProcessInfo.processInfo.systemUptime - began
            stats.passes += 1
            fresh = Sentences.split(Sentences.remainder(of: raw, after: window).text)
            // The newest pass's finished open sentences were heard with more context before them
            // (the stop's audio starts at the newest known end): where the stop's text ends a
            // sentence at the same words, their text stands and only what follows is new.
            if !joined, let lastOpen, let kept = Sentences.keep(lastOpen.sentences, in: fresh) {
                fresh = kept
                stats.keptOpen = lastOpen.sentences.count
            }
            if let prepared { tailMatch = prepared.fresh == fresh }
        }
        let before = committed.count
        var context = self.context
        var ready = 0
        while ready < fresh.count, let draft = drafts[SentenceWindow.draftKey(fresh[ready], context)] {
            committed.append(draft)
            context = self.context
            ready += 1
            stats.reused += 1
        }
        // The rest in one call; with edits (Text/EditMap.swift) a sentence the model has seen goes
        // alone (its stored edits, no model call), so only unseen text reaches the model.
        var unseen: [String] = []
        var known = 0
        let reusedBefore = stats.reused
        var calls = 0
        for sentence in fresh[ready...] {
            guard seen(sentence) else { unseen.append(sentence); continue }
            if !unseen.isEmpty { committed.append(settled(Sentences.join(unseen), stop: true, settle: settle)); unseen = []; calls += 1 }
            committed.append(settled(sentence, stop: true, settle: settle))
            known += 1
            calls += 1
        }
        if !unseen.isEmpty { committed.append(settled(Sentences.join(unseen), stop: true, settle: settle)); calls += 1 }
        // Cleanup calls the stop still made: the rest came from a tail pass.
        let stopCalls = calls - (stats.reused - reusedBefore)
        let result = committed
        // `match`: the stop heard the words the newest tail pass heard.
        var tailSummary: [String: Any] = ["passes": stats.tailPasses, "stopped": stats.tailStopped, "cleaned": stats.tailCleaned,
                                          "seconds": stats.tailSeconds, "stopCleanupCalls": stopCalls]
        if let tailMatch { tailSummary["match"] = tailMatch }
        let summary: [String: Any] = [
            "segments": stats.cuts, "preparedSeconds": Double(start) / Double(SentenceWindow.rate),
            "remainingSeconds": Double(tail.count) / Double(SentenceWindow.rate), "silentTail": silentTail,
            "passes": stats.passes, "rolls": stats.rolls, "sentences": before, "stopSentences": fresh.count,
            "stopCleaned": fresh.count - ready - known, "stopSeen": known, "settled": stats.settled, "drafts": stats.drafts, "reused": stats.reused,
            "joinedTail": joined, "reusedPass": stats.reusedPass, "stopTranscribeSeconds": transcribeSeconds,
            "afterPassSeconds": lastOpen.map { Double(total - $0.end) / Double(SentenceWindow.rate) } ?? 0,
            "afterPassSpeech": afterPass ?? 0,
            "located": stats.located, "unconfirmed": stats.unconfirmed, "keptOpen": stats.keptOpen,
            "selfPasses": stats.selfPasses, "liveSeconds": stats.liveSeconds, "selfSeconds": stats.selfSeconds,
            "tail": tailSummary,
        ]
        clear()
        // Sentences a tail pass cleaned count as cleaned before the stop.
        return (result, stopCalls == 0 ? result.count : before + ready, summary)
    }
}
