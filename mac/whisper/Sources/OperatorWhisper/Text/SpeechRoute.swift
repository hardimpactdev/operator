import Foundation

/// The speech settings: the speech model that transcribes and the
/// language (a fixed one, or Detect). Language detection is always Whisper Turbo's own (/// 2026-10-03). Only the selected models run: no fallback to another model and no second opinion
///.
///
/// A fixed language: the speech model transcribes in it. Detect: Whisper's detection alone
/// chooses the language, among the speech model's languages (its probabilities restricted to
/// them and renormalized). It runs while the user keeps talking, from `liveStart` seconds of
/// speech and every `liveStep` more, until one try is sure (p ≥ `minimumProbability`); if none
/// is sure by the stop, it detects once more on the whole recording; if that is not sure either,
/// the language of the previous dictation wins (the app sends it as `previousLanguage`; only when
/// the speech model knows it), else English. The unsure guess never decides (short clips: a
/// detector may pick a catch-all language such as Breton). The speech model then transcribes the
/// whole dictation (pause parts and the stop) in that language.
/// 
struct SpeechRoute {
    /// The speech model that transcribes (the selected one).
    var model: String
    /// The language it transcribes with.
    var language: String
    /// How the language was chosen: "fixed" (the language setting), "live" (during the
    /// recording), "pause" (at a pause part), "stop" (at the stop), "previous" (at the stop, the
    /// previous dictation's language because no detection was sure), "default" (the same, English:
    /// no earlier dictation).
    var source: String
    /// The detector that chose it (nil: a fixed language).
    var detector: String?
    /// The deciding detection: its language and probability among the speech model's languages,
    /// its raw top language over all the detector knows and that one's probability, the audio and
    /// speech it heard, and its time.
    var detected: String?
    var probability: Double?
    var raw: String?
    var rawProbability: Double?
    /// The raw probability of all the speech model's languages together, before renormalizing.
    var mass: Double?
    var audioSeconds: Double?
    var speechSeconds: Double?
    var detectSeconds: Double?
    /// Every detection of this dictation, in order.
    var attempts: [DetectAttempt] = []

    var json: [String: Any] {
        var object: [String: Any] = ["model": model, "language": language, "source": source]
        if let detector { object["detector"] = detector }
        if let detected { object["detected"] = detected }
        if let probability { object["probability"] = SpeechRouting.round(probability, 1000) }
        if let raw { object["raw"] = raw }
        if let rawProbability { object["rawProbability"] = SpeechRouting.round(rawProbability, 1000) }
        if let mass { object["mass"] = SpeechRouting.round(mass, 1000) }
        if let audioSeconds { object["audioSeconds"] = SpeechRouting.round(audioSeconds, 100) }
        if let speechSeconds { object["speechSeconds"] = SpeechRouting.round(speechSeconds, 100) }
        if let detectSeconds { object["detectSeconds"] = SpeechRouting.round(detectSeconds, 1000) }
        if !attempts.isEmpty { object["attempts"] = attempts.map(\.json) }
        return object
    }
}

/// One language detection: by which detector, when ("live", "pause", "stop"), on how much audio
/// and speech, its top two languages among the speech model's languages with the top's
/// probability (renormalized), its raw top language before that restriction with its
/// probability, the raw probability of the speech model's languages together (`mass`), and the
/// time.
struct DetectAttempt {
    var source: String
    var speechSeconds: Double
    var audioSeconds: Double
    var language: String?
    var probability: Double
    var second: String? = nil
    var raw: String? = nil
    var rawProbability: Double = 0
    var mass: Double = 0
    var detectSeconds: Double = 0
    var detector: String = LanguageDetection.whisper

    var json: [String: Any] {
        ["source": source, "speechSeconds": SpeechRouting.round(speechSeconds, 100), "audioSeconds": SpeechRouting.round(audioSeconds, 100),
         "language": language ?? NSNull(), "probability": SpeechRouting.round(probability, 1000), "second": second ?? NSNull(),
         "raw": raw ?? NSNull(), "rawProbability": SpeechRouting.round(rawProbability, 1000), "mass": SpeechRouting.round(mass, 1000),
         "detectSeconds": SpeechRouting.round(detectSeconds, 1000), "detector": detector]
    }

    var sure: Bool { language != nil && probability >= SpeechRouting.minimumProbability && mass >= SpeechRouting.minimumMass }
}

/// Auto-detect uses Whisper Turbo; fixed-language dictation does not load a detector.
/// Unknown/legacy detector names still select Whisper. Missing fields default to Auto-detect.
enum LanguageDetection {
    static let whisper = "whisper"
    static let none = "none"
    static func selected(_ value: Any?) -> String {
        let key = value as? String
        return key == none || key == "off" ? none : whisper
    }
}

enum SpeechRouting {
    static let whisper = "whisper-turbo"
    static let cohere = "cohere-transcribe"
    static let cohereNano = "cohere-transcribe-nano"
    static let models = [whisper, cohere, cohereNano]
    static func isCohere(_ key: String?) -> Bool { key == cohere || key == cohereNano }
    /// Cohere Transcribe's languages (CohereTranscriber.languages).
    static let cohereLanguages: Set<String> = ["en", "fr", "de", "it", "es", "pt", "el", "nl", "pl", "zh", "ja", "ko", "vi", "ar"]
    /// Detect while recording once the recording holds `liveStart` seconds of speech
    /// (SpeechActivity's measure), then each time it holds `liveStep` more, until one detection is
    /// sure or `liveLimit` is reached (detection hears the first 30 s). One Whisper detection on
    /// the 10 s window takes about 0.075 s (M4 Max) to 0.22 s (M4). A try is never queued behind
    /// another of the same recording.
    static let liveStart = 1.0
    static let liveStep = 0.5
    static let liveLimit = 30.0
    /// Whisper's detection pads the audio to this many seconds (not 30: 3.4 times faster and as
    /// sure from 1 s of speech on).
    static let whisperWindow = 10.0
    /// A pause part detects again only when it holds this much more speech than the last try.
    static let pauseGain = 1.0
    /// A detection is sure at this probability, when the speech model's languages together hold
    /// at least `minimumMass` of the detector's raw probability. On the maintainer's dictations (2026-10-02,
    /// with a dedicated detector since removed) every right language had a mass of 0.4 or more,
    /// every wrong one 0.02 or less.
    static let minimumProbability = 0.9
    static let minimumMass = 0.3
    /// At the stop a lower bar decides: the newest detection's top language at p ≥ this (and
    /// `minimumMass`) wins over the doubt rule. Short switches to German or Dutch
    /// ended at 0.65 and 0.83, Whisper right both times, and "previous language" picked the wrong one.
    static let stopProbability = 0.6
    /// How often a growing recording is checked for enough speech (samples, 0.25 s).
    static let checkStep = 4000

    /// The languages `model` transcribes (Whisper's codes).
    static func languages(_ model: String) -> Set<String> {
        isCohere(model) ? cohereLanguages : WhisperLanguages.all
    }

    /// A fixed language for `model` (a regional code like "pt-BR" counts as "pt"), or nil when the
    /// model does not know it.
    static func fixedLanguage(_ language: String, model: String) -> String? {
        guard language != "auto" else { return nil }
        if languages(model).contains(language) { return language }
        let base = String(language.split(separator: "-").first ?? "")
        return languages(model).contains(base) ? base : nil
    }

    static func fixed(_ language: String, model: String) -> SpeechRoute? {
        if isCohere(model) && language == "auto" {
            return SpeechRoute(model: model, language: "auto", source: "auto")
        }
        return fixedLanguage(language, model: model).map { SpeechRoute(model: model, language: $0, source: "fixed") }
    }

    /// A detector's probabilities (any order) restricted to `allowed`, renormalized, highest first.
    static func restrict(_ probabilities: [(language: String, probability: Double)], to allowed: Set<String>)
        -> [(language: String, probability: Double)] {
        let kept = probabilities.filter { allowed.contains($0.language) }
        let total = kept.reduce(0) { $0 + $1.probability }
        guard total > 0 else { return [] }
        return kept.map { (language: $0.language, probability: $0.probability / total) }.sorted { $0.probability > $1.probability }
    }

    /// One detection from a detector's language probabilities, restricted to `allowed`.
    static func attempt(_ probabilities: [(language: String, probability: Double)], allowed: Set<String>, source: String,
                        speechSeconds: Double = 0, audioSeconds: Double = 0, detectSeconds: Double = 0,
                        detector: String = LanguageDetection.whisper) -> DetectAttempt {
        let raw = probabilities.max { $0.probability < $1.probability }
        let ranked = restrict(probabilities, to: allowed)
        return DetectAttempt(source: source, speechSeconds: speechSeconds, audioSeconds: audioSeconds, language: ranked.first?.language,
                             probability: ranked.first?.probability ?? 0, second: ranked.dropFirst().first?.language,
                             raw: raw?.language, rawProbability: raw?.probability ?? 0,
                             mass: probabilities.filter { allowed.contains($0.language) }.reduce(0) { $0 + $1.probability },
                             detectSeconds: detectSeconds, detector: detector)
    }

    /// The language when no detection was sure (in doubt, the previous
    /// dictation's language, else English; never the unsure detector's guess).
    static let fallbackLanguage = "en"

    /// The route after `attempts` (the last is the newest), or nil to wait for more audio. A sure
    /// try decides. At the stop (`final`) without a sure try: `previous` (the previous dictation's
    /// language, when the speech model knows it, source "previous"), else English (source
    /// "default"). The unsure detector's guess is kept in `detected` for the tooltip.
    static func decide(_ attempts: [DetectAttempt], model: String, final: Bool, previous: String? = nil) -> SpeechRoute? {
        let deciding = attempts.last(where: \.sure) ?? (final ? attempts.last : nil)
        guard final || deciding != nil else { return nil }
        // Sure while talking (p ≥ minimumProbability), or clear enough at the stop (stopProbability).
        let sure = (deciding?.sure ?? false) || (final && deciding.map { $0.language != nil && $0.probability >= stopProbability && $0.mass >= minimumMass } ?? false)
        let known = previous.flatMap { languages(model).contains($0) ? $0 : nil }
        let language = sure ? deciding!.language! : known ?? fallbackLanguage
        let source = sure ? deciding!.source : known != nil ? "previous" : "default"
        return SpeechRoute(model: model, language: language, source: source, detector: deciding?.detector, detected: deciding?.language,
                           probability: deciding?.probability, raw: deciding?.raw, rawProbability: deciding?.rawProbability,
                           mass: deciding?.mass, audioSeconds: deciding?.audioSeconds, speechSeconds: deciding?.speechSeconds,
                           detectSeconds: deciding?.detectSeconds, attempts: attempts)
    }

    /// Whether a recording with `speech` seconds of speech is due for a live try, when the last
    /// detection heard `tried` seconds (nil: none yet). Also due every `liveStep` seconds of
    /// recording after the last try (`audio`, `triedAudio`) while the audio since that try still
    /// has speech (`recentSpeech`, against the whole recording's noise floor): SpeechActivity's
    /// measure undercounts some real voices (a 3.7 s Dutch dictation got one
    /// live try at 1.18 s of speech and counted 0.54 s at the stop), so an unsure dictation still
    /// gets more tries before the stop.
    static func due(speech: Double, tried: Double?, audio: Double = 0, triedAudio: Double? = nil, recentSpeech: Double = 0) -> Bool {
        guard let tried else { return speech >= liveStart }
        guard tried < liveLimit else { return false }
        if speech >= tried + liveStep { return true }
        guard let triedAudio, triedAudio < liveLimit else { return false }
        return audio >= triedAudio + liveStep && recentSpeech >= recentMinimum
    }

    /// Speech the audio since the last live try must hold for a retry on recording time.
    static let recentMinimum = 0.1

    /// The window Whisper's detection pads to at the stop: 30 s when Whisper also transcribes
    /// (Whisper's own detection: its transcription reuses that encoder pass for the first
    /// window), else `whisperWindow`.
    static func stopWindow(model: String) -> Double {
        model == whisper ? 30 : whisperWindow
    }

    /// The shortest prefix (in 0.1 s steps) that holds `seconds` of speech, or nil (measurements).
    static func speechPrefix(_ audio: [Float], seconds: Double) -> Int? {
        let step = 1600
        var end = step
        while end <= audio.count {
            if SpeechActivity.speechSeconds(Array(audio[..<end])) >= seconds { return end }
            end += step
        }
        return SpeechActivity.speechSeconds(audio) >= seconds ? audio.count : nil
    }

    static func round(_ value: Double, _ scale: Double) -> Double { (value * scale).rounded() / scale }
}
