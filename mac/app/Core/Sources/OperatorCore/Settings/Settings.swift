import Foundation

/// An app by bundle ID and display name (Paragraphs and lists, Dictionary scopes, import files).
public struct AppRef: Sendable, Hashable, Codable {
    public var id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }

    /// `{id: string, name: string}`, or nil for anything else.
    init?(json: StoredJSON?) {
        guard let id = json?["id"]?.string, let name = json?["name"]?.string else { return nil }
        self.init(id: id, name: name)
    }
    var stored: StoredJSON { .object(["id": .string(id), "name": .string(name)]) }
}

/// Settings → Paragraphs and lists.
public enum LayoutMode: String, Sendable, Codable, CaseIterable {
    case off, apps, everywhere
}

/// The speech recognition model.
public enum SpeechEngine: String, Sendable, Codable, CaseIterable {
    case cohere = "cohere-transcribe"
    case cohereNano = "cohere-transcribe-nano"

    public var name: String {
        switch self {
        case .cohere: "Cohere Transcribe 2"
        case .cohereNano: "Cohere Transcribe 2 Nano"
        }
    }
}

/// The language model for all dictation cleanup roles. Speech recognition is unchanged.
public enum CleanupEngine: String, Sendable, Codable, CaseIterable {
    case qwen = "qwen35-4b"
    case gemma4 = "gemma4-e4b"
    case gemma4E2B = "gemma4-e2b"

    public var name: String {
        switch self {
        case .qwen: "Qwen3.5 4B"
        case .gemma4: "Gemma 4 E4B"
        case .gemma4E2B: "Gemma 4 E2B"
        }
    }
    public func model(memoryBytes: UInt64) -> String {
        memoryBytes < DictationSettings.largeMemoryBytes ? "none" : rawValue
    }
}

/// The dictation language. Missing or invalid stored values use automatic detection.
public enum DictationLanguage: String, Sendable, Codable, CaseIterable {
    case auto, english = "en"
    public var name: String { self == .auto ? "Auto-detect" : "English" }
}

/// The menu-bar panel's view ("transcriptions" or "routines").
public enum PanelView: String, Sendable, Codable, CaseIterable {
    case transcriptions, commands
}

/// Operator's settings (`state/settings.json`), with the Tauri app's defaults. A field of the wrong
/// type reads as its default (a damaged value must not break launch); fields this build does not
/// know are kept in `extra` and written back unchanged.
public struct Settings: Sendable, Hashable, Codable {
    /// The dictation shortcut: Operator's default is double-tap right Option.
    public static let defaultShortcut = "double:rightOption"
    /// Paragraphs and lists covers Mail and WhatsApp unless chosen otherwise.
    public static let defaultLayoutApps = [AppRef(id: "com.apple.mail", name: "Mail"),
                                           AppRef(id: "net.whatsapp.WhatsApp", name: "WhatsApp")]

    public var recordingSounds = true
    /// CoreAudio device UID; empty means the system default.
    public var microphone = ""
    public var microphoneName = ""
    /// `double:<mod>`, `hold:<mod>`, `press:<combo>` or `hold:<combo>`.
    public var shortcut = Settings.defaultShortcut
    public var streamText = false
    /// Sentence rewrite.
    public var rewrite = true
    /// Established unit symbols after written numbers, without model inference.
    public var abbreviateUnits = true
    public var profanityFilter = false
    /// Spoken marks become characters: "base colon 5" → base:5, "feature slash login" → feature/login.
    public var spokenPunctuation = true
    public var cleanupEngine = CleanupEngine.qwen
    public var cleanupEnabled = true
    public var speechEngine = SpeechEngine.cohere
    public var language = DictationLanguage.auto
    /// Off is separate from the last engine, so disabling cleanup never erases its preferences.
    public var cleanupSelection: CleanupEngine? {
        get { cleanupEnabled ? cleanupEngine : nil }
        set {
            cleanupEnabled = newValue != nil
            if let newValue { cleanupEngine = newValue }
        }
    }
    public var layout = LayoutMode.apps
    public var layoutApps = Settings.defaultLayoutApps
    public var screenContext = false
    public var server = ServerSettings()
    /// First-run setup finished or skipped.
    public var onboarded = false
    public var voiceCommands = true
    /// Opt-in: Cohere Transcribe 2 (the full model) and Gemma 4 E4B on the worker's Metal engines instead of MLX.
    public var cohereMetal = false
    /// Opt-in: after a paste, notice when the user fixes a word of it in the same field.
    public var learnFromCorrections = false
    public var panelView = PanelView.transcriptions
    /// Fields of other builds, kept as stored.
    public var extra: [String: StoredJSON] = [:]

    public init() {}

    public init(from decoder: any Decoder) throws { self.init(json: try decoder.storedObject()) }
    public func encode(to encoder: any Encoder) throws { try StoredJSON.object(json).encode(to: encoder) }

    /// Setup shows until it is finished or skipped, and only on an install without transcripts.
    public func needsSetup(runs: [Run]) -> Bool { !onboarded && runs.isEmpty }

    static let keys: Set<String> = ["recordingSounds", "microphone", "microphoneName", "shortcut", "streamText",
                                    "rewrite", "layout", "layoutApps", "screenContext", "server", "onboarded",
                                    "voiceCommands", "panelView", "cleanupEngine", "cleanupEnabled", "speechEngine", "language", "abbreviateUnits", "profanityFilter",
                                    "spokenPunctuation", "cohereMetal", "learnFromCorrections"]

    public init(json: [String: StoredJSON]) {
        recordingSounds = json["recordingSounds"]?.bool ?? recordingSounds
        microphone = json["microphone"]?.string ?? microphone
        microphoneName = json["microphoneName"]?.string ?? microphoneName
        shortcut = Settings.shortcut(json["shortcut"])
        streamText = json["streamText"]?.bool ?? streamText
        rewrite = json["rewrite"]?.bool ?? rewrite
        abbreviateUnits = json["abbreviateUnits"]?.bool ?? abbreviateUnits
        profanityFilter = json["profanityFilter"]?.bool ?? profanityFilter
        spokenPunctuation = json["spokenPunctuation"]?.bool ?? spokenPunctuation
        // Retired or unknown engines migrate to Qwen; cleanupEnabled still preserves Off.
        cleanupEngine = json["cleanupEngine"]?.string.flatMap(CleanupEngine.init(rawValue:)) ?? .qwen
        cleanupEnabled = json["cleanupEnabled"]?.bool ?? true
        speechEngine = json["speechEngine"]?.string.flatMap(SpeechEngine.init(rawValue:)) ?? .cohere
        language = json["language"]?.string.flatMap(DictationLanguage.init(rawValue:)) ?? .auto
        layout = Settings.layout(json["layout"])
        layoutApps = Settings.layoutApps(json["layoutApps"])
        screenContext = json["screenContext"]?.bool ?? screenContext
        server = json["server"]?.object.map(ServerSettings.init(json:)) ?? server
        onboarded = json["onboarded"]?.bool ?? onboarded
        voiceCommands = json["voiceCommands"]?.bool ?? voiceCommands
        cohereMetal = json["cohereMetal"]?.bool ?? cohereMetal
        learnFromCorrections = json["learnFromCorrections"]?.bool ?? learnFromCorrections
        panelView = Settings.panelView(json["panelView"]?.string) ?? panelView
        extra = json.filter { !Settings.keys.contains($0.key) }
    }

    public var json: [String: StoredJSON] {
        var json = extra
        json["recordingSounds"] = .bool(recordingSounds)
        json["microphone"] = .string(microphone)
        json["microphoneName"] = .string(microphoneName)
        json["shortcut"] = .string(shortcut)
        json["streamText"] = .bool(streamText)
        json["rewrite"] = .bool(rewrite)
        json["abbreviateUnits"] = .bool(abbreviateUnits)
        json["profanityFilter"] = .bool(profanityFilter)
        json["spokenPunctuation"] = .bool(spokenPunctuation)
        json["cleanupEngine"] = .string(cleanupEngine.rawValue)
        json["cleanupEnabled"] = .bool(cleanupEnabled)
        json["speechEngine"] = .string(speechEngine.rawValue)
        json["language"] = .string(language.rawValue)
        json["layout"] = .string(layout.rawValue)
        json["layoutApps"] = .array(layoutApps.map(\.stored))
        json["screenContext"] = .bool(screenContext)
        json["server"] = .object(server.json)
        json["onboarded"] = .bool(onboarded)
        json["voiceCommands"] = .bool(voiceCommands)
        json["cohereMetal"] = .bool(cohereMetal)
        json["learnFromCorrections"] = .bool(learnFromCorrections)
        json["panelView"] = .string(panelView.rawValue)
        return json
    }

    // MARK: Normalisation shared with the legacy import

    /// Normalize legacy, disabled and invalid values through the keyboard's setting parser.
    static func shortcut(_ value: StoredJSON?) -> String {
        Shortcut.setting(value?.string).name
    }

    /// The former switch: true is everywhere, false is off; anything else is the default (apps).
    static func layout(_ value: StoredJSON?) -> LayoutMode {
        switch value {
        case .bool(true)?: .everywhere
        case .bool(false)?: .off
        case .string(let text)?: LayoutMode(rawValue: text) ?? .apps
        default: .apps
        }
    }

    /// Accepted when the value is an array: its `{id, name}` entries (possibly none).
    static func layoutApps(_ value: StoredJSON?) -> [AppRef] {
        guard let list = value?.array else { return defaultLayoutApps }
        return list.compactMap(AppRef.init(json:))
    }

    /// "routines" is the Tauri app's name for the Commands view.
    static func panelView(_ value: String?) -> PanelView? {
        switch value {
        case "transcriptions": .transcriptions
        case "commands", "routines": .commands
        default: nil
        }
    }
}

/// Who this Mac is signed in to the Operator platform as.
public struct ServerAccount: Sendable, Hashable, Codable {
    public var user: String
    public var team: String
    public var device: String
    public init(user: String, team: String, device: String) { self.user = user; self.team = team; self.device = device }

    init?(json: StoredJSON?) {
        guard let user = json?["user"]?.string, let team = json?["team"]?.string, let device = json?["device"]?.string else { return nil }
        self.init(user: user, team: team, device: device)
    }
}

public enum RemoteProvider: String, CaseIterable, Sendable {
    case selfHosted, openAI
    public var name: String {
        switch self {
        case .selfHosted: "Self-hosted Operator server"
        case .openAI: "OpenAI GPT Transcribe"
        }
    }
}

public enum OpenAITranscriptionMode: String, CaseIterable, Sendable {
    case standard, live

    public var name: String { self == .standard ? "Standard" : "Live" }
    public var model: String { self == .standard ? "gpt-transcribe" : "gpt-live-transcribe" }

    static func forModel(_ model: String?) -> Self? {
        allCases.first { $0.model == model }
    }
}

public struct ServerSettings: Sendable, Hashable, Codable {
    public var provider: RemoteProvider = .selfHosted
    public var openAIMode: OpenAITranscriptionMode = .standard
    public var usesOperator: Bool { enabled && provider == .selfHosted }
    public var usesOpenAI: Bool { enabled && provider == .openAI }
    public var enabled = false
    /// The single dictation endpoint returned by the platform.
    public var address = ""
    /// A hand-entered client token from before device sign-in. A signed-in device's token lives in
    /// the Keychain and is never written here (see `json`).
    public var token = ""
    /// The platform's web address, e.g. https://operator.example.com.
    public var platform = ""
    public var account: ServerAccount?
    public var extra: [String: StoredJSON] = [:]

    public init() {}

    public init(from decoder: any Decoder) throws { self.init(json: try decoder.storedObject()) }
    public func encode(to encoder: any Encoder) throws { try StoredJSON.object(json).encode(to: encoder) }

    /// `keepLocal` is gone (the local models always stay loaded); listed so it is dropped when read.
    static let keys: Set<String> = ["enabled", "provider", "openAIMode", "address", "addresses", "token", "keepLocal", "platform", "account"]

    public init(json: [String: StoredJSON]) {
        enabled = json["enabled"]?.bool ?? enabled
        if let value = json["provider"]?.string {
            if let choice = RemoteProvider(rawValue: value) { provider = choice }
            else { enabled = false }
        }
        openAIMode = json["openAIMode"]?.string.flatMap(OpenAITranscriptionMode.init(rawValue:)) ?? .standard
        // Legacy lists become their first endpoint; no sign-in or Keychain change.
        address = json["address"]?.string ?? ServerAddresses.legacyFirst(json["addresses"]?.string ?? "")
        token = json["token"]?.string ?? token
        platform = json["platform"]?.string ?? platform
        account = ServerAccount(json: json["account"])
        extra = json.filter { !ServerSettings.keys.contains($0.key) }
    }

    /// As stored: a signed-in device's token stays out (`storedServer`).
    public var json: [String: StoredJSON] {
        var json = extra
        json["provider"] = .string(provider.rawValue)
        json["openAIMode"] = .string(openAIMode.rawValue)
        json["enabled"] = .bool(enabled)
        json["address"] = .string(address)
        json["token"] = .string(account == nil ? token : "")
        json["platform"] = .string(platform)
        if let account {
            json["account"] = .object(["user": .string(account.user), "team": .string(account.team), "device": .string(account.device)])
        } else {
            json["account"] = nil
        }
        return json
    }
}
