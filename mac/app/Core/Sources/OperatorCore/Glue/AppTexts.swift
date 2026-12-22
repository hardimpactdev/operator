import Foundation

/// User-facing texts the pages build from state, ported from the Tauri app (App.tsx, server.ts,
/// TranscriptList.tsx, languages.ts) so they stay word for word.
public enum AppTexts {
    // MARK: Dictation shortcut

    /// The detail under Settings → Dictation shortcut (App.tsx `shortcutDetail`). A refusal from
    /// the recorder shows here, with a final period.
    public static func shortcutDetail(_ shortcut: Shortcut, recording: Bool, error: String?) -> String {
        let sends = " Return finishes and sends."
        if recording { return "Press a modifier key such as left ⌥, or a combination such as ⌃⌥Space. Escape stops." }
        if let error { return error.hasSuffix(".") ? error : error + "." }
        if shortcut.modifierKey == .fn {
            return "If fn also opens emoji or dictation, set System Settings → Keyboard → Press 🌐 key to Do Nothing."
        }
        switch shortcut.mode {
        case .hold: return "Hold to speak, release to finish.\(sends)\(shortcut.modifierKey != nil ? " Another key while holding cancels." : "")"
        case .press: return "Press to start, press again to finish.\(sends) Escape cancels."
        case .double: return "A single tap finishes.\(sends) Escape cancels."
        }
    }

    /// The empty Transcriptions page's hint (App.tsx `noTranscriptions`): start, key, finish.
    public static func emptyHint(_ shortcut: Shortcut) -> (start: String, key: String, rest: String) {
        let parts = shortcut.parts
        return (parts.start, parts.key, "in any app to start dictating.\n\(parts.finish)")
    }

    // MARK: Microphone

    /// Settings → Microphone's detail (App.tsx `microphoneHint`).
    public static func microphoneHint(chosen: String, microphones: [DictationMicrophone], defaultUID: String,
                                      lastInput: DictationInputDevice?, product: String = "Operator") -> String? {
        if let lastInput, lastInput.fellBack {
            return "Your chosen microphone was unavailable, so the last recording used \(lastInput.name)."
        }
        let chosenDevice = microphones.first { $0.uid == chosen }
        let defaultDevice = microphones.first { $0.uid == defaultUID }
        if (chosen.isEmpty ? defaultDevice : chosenDevice ?? defaultDevice)?.bluetooth == true {
            return "Bluetooth microphones switch headphones to a lower-quality mode and can respond slowly."
        }
        if !chosen.isEmpty && chosenDevice == nil { return "Not connected. \(product) uses the system default until it returns." }
        return nil
    }

    /// The microphone picker's choices: System default first, then each input; a saved one that is
    /// not connected stays listed.
    public static func microphoneOptions(chosen: String, chosenName: String, microphones: [DictationMicrophone],
                                         defaultUID: String) -> [(value: String, title: String)] {
        let defaultName = microphones.first { $0.uid == defaultUID }?.name
        var options: [(value: String, title: String)] = [("", defaultName.map { "System default (\($0))" } ?? "System default")]
        options += microphones.map { ($0.uid, $0.name + ($0.bluetooth ? " · Bluetooth" : "")) }
        if !chosen.isEmpty && !microphones.contains(where: { $0.uid == chosen }) {
            options.append((chosen, "\(chosenName.isEmpty ? "Saved microphone" : chosenName) · not connected"))
        }
        return options
    }

    // MARK: Operator server (server.ts)

    /// "Use an Operator server"'s detail (`serverStatusText`).
    public static func serverStatus(_ settings: DictationServerSettings, _ status: ServerConnectionStatus?) -> String? {
        guard settings.enabled else { return nil }
        guard settings.isReady else { return "Sign in to use the server." }
        guard let status, status.state != "off", status.state != "connecting" else { return "Connecting…" }
        if status.state == "ready" {
            let latency = status.latency.map { " · \(max(1, Int($0.rounded()))) ms" } ?? ""
            return "Connected to \(status.name ?? "the server")\(latency). Dictation runs there."
        }
        return "Not reachable\(status.error.map { " (\($0))" } ?? ""). Dictation runs on this Mac."
    }

    public struct TestRow: Sendable, Equatable {
        public enum Tone: Sendable { case success, failed, neutral, working }
        public var title: String
        public var detail: String
        public var tone: Tone
        public init(title: String, detail: String, tone: Tone) {
            self.title = title; self.detail = detail; self.tone = tone
        }
    }

    /// Four stable rows, from the initial progress state through the final answer.
    public static func serverTestRows(_ state: ServerTestState?, settings: DictationServerSettings,
                                      status: ServerConnectionStatus?, lastServer: StoredJSON? = nil) -> [TestRow] {
        let done = state?.result != nil
        let fields = state?.result ?? state?.progress ?? [:]
        let error = fields["error"]?.string
        func check(_ key: String, title: String, waiting: String, success: (HelperJSON) -> String) -> TestRow {
            if let error { return TestRow(title: title, detail: error, tone: .failed) }
            let value = fields[key]
            if value?["ok"]?.bool == true { return TestRow(title: title, detail: success(value!), tone: .success) }
            if let why = value?["error"]?.string { return TestRow(title: title, detail: sentence(why), tone: .failed) }
            if done { return TestRow(title: title, detail: "Not checked: the connection failed.", tone: .failed) }
            return TestRow(title: title, detail: waiting, tone: .working)
        }
        let address = check("address", title: "Address", waiting: "Connecting to \(shortAddress(settings.address))…") { value in
            if let detail = value["detail"]?.string { return detail }
            let server = [value["server"]?.string, value["version"]?.string].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            return "\(shortAddress(settings.address)) — \(server) · \(ms(value["roundTrip"]?.double ?? 0)) round trip."
        }
        let token = check("token", title: "Token", waiting: "Checking this Mac's token…") { value in
            let user = value["user"]?.string ?? ""
            return user.isEmpty ? "The server accepted this Mac's token." : "The server accepted \(user)'s device token."
        }
        let gpu = check("gpu", title: "GPU", waiting: "\(fields["phase"]?.string == "gpu" ? "Testing language detection" : "Waiting for the connection")…") { value in
            let name = fields["address"]?["server"]?.string ?? "the server"
            let share = value["gpu"]?.double.map { ", \(ms($0)) of it on the GPU" } ?? ""
            return "Language detection on \(name): \(ms(value["total"]?.double ?? 0))\(share)."
        }
        let now = done ? dictationNow(settings: settings, status: status, lastServer: lastServer)
            : TestRow(title: "Dictation now", detail: "Waiting for the checks…", tone: .working)
        return [address, token, gpu, now]
    }

    static func dictationNow(settings: DictationServerSettings, status: ServerConnectionStatus?, lastServer: StoredJSON?) -> TestRow {
        let name = status?.name ?? "the server"
        let line = lastServer.flatMap(serverLine).map { " Last dictation: \($0)." } ?? ""
        if status?.state == "ready" {
            return TestRow(title: "Dictation now", detail: "Runs on \(name). This Mac keeps its models loaded for a fallback.\(line)", tone: .success)
        }
        guard let status, status.state != "off", status.state != "connecting" else {
            return TestRow(title: "Dictation now", detail: "Runs on this Mac while it connects.\(line)", tone: .neutral)
        }
        return TestRow(title: "Dictation now", detail: "Runs on this Mac: \(name) is not reachable\(status.error.map { " (\($0))" } ?? "").\(line)", tone: .neutral)
    }

    /// Where a dictation's models ran (`serverLine`); nil when no call was counted.
    public static func serverLine(_ server: StoredJSON) -> String? {
        if server["provider"]?.string == "openAI" {
            if let why = server["fallback"]?.string { return "Transcribed on this Mac. " + why }
            return RemoteProvider.openAI.name
        }
        let name = server["name"]?.string ?? "the server"
        let calls = Int(server["calls"]?.number ?? 0), local = Int(server["localCalls"]?.number ?? 0)
        let total = calls + local
        guard total > 0 else { return nil }
        if local == 0 { return "Models on \(name)" }
        let why = server["fallback"]?.string.map { " (\($0))" } ?? ""
        if calls == 0 { return "Models on this Mac: \(name) unavailable\(why)" }
        return "Models on \(name), \(local) of \(total) calls on this Mac\(why)"
    }

    private static func ms(_ value: Double) -> String { "\(max(1, Int(value.rounded()))) ms" }
    private static func capital(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }
    private static func sentence(_ text: String) -> String { capital(text) + (text.hasSuffix(".") || text.hasSuffix(")") ? "" : ".") }
    private static func shortAddress(_ address: String) -> String {
        address.hasPrefix("ws://") ? String(address.dropFirst(5)) : address
    }

    // MARK: Transcripts (TranscriptList.tsx, languages.ts)

    /// The language tag: nil for English, automatic or unknown values.
    public static func languageLabel(_ code: String?) -> String? {
        guard let code, !code.isEmpty, !["auto", "en", "english"].contains(code.lowercased()) else { return nil }
        return languageName(code)
    }

    public static func languageName(_ code: String) -> String {
        let key = code.lowercased()
        if let name = whisperLanguages[key] { return name }
        if let name = Locale(identifier: "en").localizedString(forLanguageCode: key), name.lowercased() != key { return name }
        return code.uppercased()
    }

    /// Use the recognizer recorded for this run, even after the user switches providers.
    public static func recognitionHint(_ run: Run) -> String {
        let model = run.model ?? run.route?["model"]?.string
        if OpenAITranscriptionMode.forModel(model) != nil { return "What \(RemoteProvider.openAI.name) heard." }
        if model?.hasPrefix("cohere-transcribe") == true {
            return run.server?["fallback"]?.string == nil ? "What Cohere heard." : "What Cohere heard on this Mac."
        }
        return "The transcript before formatting."
    }

    /// The time's tooltip: words, speech length, processing time, an older speech model, the speech
    /// route, where the models ran, Dictionary fixes and post-processing.
    public static func runDetails(_ run: Run) -> String {
        var first = ["\(Transcripts.wordCount(run.text)) words"]
        if let duration = run.duration, duration > 0 {
            first.append(duration < 60 ? String(format: "%.1f s of speech", duration)
                         : "\(Int(duration / 60)) min \(Int((duration.truncatingRemainder(dividingBy: 60)).rounded())) s of speech")
        }
        if let seconds = run.seconds, seconds > 0 {
            first.append(seconds < 1 ? "written in \(Int((seconds * 1000).rounded())) ms" : String(format: "written in %.1f s", seconds))
        }
        let server = run.server.flatMap(serverLine)
        let openAIMode = OpenAITranscriptionMode.forModel(run.model)
        if run.route == nil, let model = run.model, model != "cohere-transcribe" {
            let name = openAIMode != nil ? RemoteProvider.openAI.name : speechName(model)
            if name != server { first.append(name) }
        }
        var lines = [first.joined(separator: " · ")]
        if let route = run.route, route.object != nil { lines.append(routeLine(route, runLanguage: run.language)) }
        if let server {
            if let mode = openAIMode {
                lines.append("\(server) · \(mode.name)")
            } else {
                lines.append(server)
            }
        }
        let fixes = (run.termFix?.array ?? []).compactMap { fix -> String? in
            guard let term = fix["term"]?.string, let heard = fix["heard"]?.string else { return nil }
            return "\(term) (heard: \(heard))"
        }
        if !fixes.isEmpty { lines.append("Dictionary fix: \(fixes.joined(separator: ", "))") }
        if let cleanup = run.cleanup { lines += cleanupLines(cleanup) }
        return lines.joined(separator: "\n")
    }

    public static let notPastedHelp = "Not pasted: the app changed, nothing had focus, or the paste did not land. The text was left on the clipboard."

    static let speechNames = ["whisper-turbo": "Whisper large-v3 Turbo", "cohere-transcribe": "Cohere Transcribe", "cohere-transcribe-nano": "Cohere Transcribe 2 Nano"]

    /// Whisper large-v3's languages with mlx-audio's English names (languages.ts).
    static let whisperLanguages: [String: String] = [
        "en": "English", "zh": "Chinese", "de": "German", "es": "Spanish", "ru": "Russian", "ko": "Korean", "fr": "French",
        "ja": "Japanese", "pt": "Portuguese", "tr": "Turkish", "pl": "Polish", "ca": "Catalan", "nl": "Dutch", "ar": "Arabic",
        "sv": "Swedish", "it": "Italian", "id": "Indonesian", "hi": "Hindi", "fi": "Finnish", "vi": "Vietnamese", "he": "Hebrew",
        "uk": "Ukrainian", "el": "Greek", "ms": "Malay", "cs": "Czech", "ro": "Romanian", "da": "Danish", "hu": "Hungarian",
        "ta": "Tamil", "no": "Norwegian", "th": "Thai", "ur": "Urdu", "hr": "Croatian", "bg": "Bulgarian", "lt": "Lithuanian",
        "la": "Latin", "mi": "Maori", "ml": "Malayalam", "cy": "Welsh", "sk": "Slovak", "te": "Telugu", "fa": "Persian",
        "lv": "Latvian", "bn": "Bengali", "sr": "Serbian", "az": "Azerbaijani", "sl": "Slovenian", "kn": "Kannada",
        "et": "Estonian", "mk": "Macedonian", "br": "Breton", "eu": "Basque", "is": "Icelandic", "hy": "Armenian",
        "ne": "Nepali", "mn": "Mongolian", "bs": "Bosnian", "kk": "Kazakh", "sq": "Albanian", "sw": "Swahili", "gl": "Galician",
        "mr": "Marathi", "pa": "Punjabi", "si": "Sinhala", "km": "Khmer", "sn": "Shona", "yo": "Yoruba", "so": "Somali",
        "af": "Afrikaans", "oc": "Occitan", "ka": "Georgian", "be": "Belarusian", "tg": "Tajik", "sd": "Sindhi",
        "gu": "Gujarati", "am": "Amharic", "yi": "Yiddish", "lo": "Lao", "uz": "Uzbek", "fo": "Faroese", "ht": "Haitian Creole",
        "ps": "Pashto", "tk": "Turkmen", "nn": "Nynorsk", "mt": "Maltese", "sa": "Sanskrit", "lb": "Luxembourgish",
        "my": "Myanmar", "bo": "Tibetan", "tl": "Tagalog", "mg": "Malagasy", "as": "Assamese", "tt": "Tatar",
        "haw": "Hawaiian", "ln": "Lingala", "ha": "Hausa", "ba": "Bashkir", "jw": "Javanese", "su": "Sundanese",
        "yue": "Cantonese",
    ]
}
