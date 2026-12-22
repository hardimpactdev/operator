import Foundation

/// This Mac, for Set up (`system.rs` `system_info`).
public struct MacSystem: Sendable, Equatable {
    public var appleSilicon: Bool
    /// Running under Rosetta.
    public var translated: Bool
    public var memoryBytes: UInt64?
    public init(appleSilicon: Bool, translated: Bool, memoryBytes: UInt64?) {
        self.appleSilicon = appleSilicon; self.translated = translated; self.memoryBytes = memoryBytes
    }

    /// Apple silicon, natively.
    public var supported: Bool { appleSilicon && !translated }
    /// Whole gigabytes, as Activity Monitor rounds them.
    public var gigabytes: Int? { memoryBytes.map { Int((Double($0) / Double(1 << 30)).rounded()) } }
}

/// Download sizes from the pinned model list (`whisper/Resources/models.json`, bundled as
/// `Resources/speech/models.json`), as `modelSize` in `src/models.ts` shows them ("1.6 GB").
public struct ModelSizes: Sendable, Equatable {
    public var bytes: [String: UInt64]
    public init(bytes: [String: UInt64]) { self.bytes = bytes }

    /// The list's sizes on 2026-10-13, for a bundle without the file (UI work, the demo).
    public static let pinned = ModelSizes(bytes: ["whisper-turbo": 1_618_633_596, "cohere-transcribe": 2_569_484_167, "qwen35-4b": 3_054_293_404])

    /// Each model's files added up; nil when the data is not a model list.
    public init?(modelList data: Data) {
        guard let list = try? JSONDecoder().decode(HelperJSON.self, from: data), let models = list["models"]?.array else { return nil }
        var bytes: [String: UInt64] = [:]
        for model in models {
            guard let key = model["key"]?.string else { continue }
            bytes[key] = (model["files"]?.array ?? []).reduce(0) { $0 + UInt64(max(0, $1["size"]?.double ?? 0)) }
        }
        self.init(bytes: bytes)
    }

    /// "1.6 GB", or "" for a model the list does not have.
    public func size(_ key: String) -> String {
        guard let bytes = bytes[key], bytes > 0 else { return "" }
        return String(format: "%.1f GB", Double(bytes) / 1e9)
    }
}

/// The speech model as Set up sees it.
public struct SetupModelState: Sendable, Equatable {
    public var loaded: Bool
    public var loading: Bool
    /// 0–1 while downloading.
    public var progress: Double?
    public var message: String
    /// The worker's plain message, when the model failed.
    public var error: String?
    public init(loaded: Bool, loading: Bool, progress: Double? = nil, message: String = "", error: String? = nil) {
        self.loaded = loaded; self.loading = loading; self.progress = progress; self.message = message; self.error = error
    }

    /// From the coordinator: its speech model loaded, loading or failed.
    @MainActor public init(_ c: DictationCoordinator) {
        let loaded = c.loaded == c.selected
        self.init(loaded: loaded, loading: c.status == .loading, progress: c.downloadProgress, message: c.message,
                  error: !loaded && !c.error.isEmpty ? c.error : nil)
    }

    /// Retry instead of the bar: the model failed and nothing loads now.
    public var failed: Bool { error != nil && !loading }
}

/// First-run setup's texts (port of `src/Onboarding.tsx`). Errors name what to do, never a
/// developer command.
public enum SetupTexts {
    public static let lead = "Operator writes what you say into any app. Speech stays on this Mac. Set up these things once."
    public static let speechName = "Cohere Transcribe and Whisper large-v3 Turbo"
    public static let cleanupName = "Qwen3.5 4B"

    /// Nil while this Mac is being checked.
    public static func mac(_ system: MacSystem?) -> String {
        guard let system else { return "Checking…" }
        if !system.appleSilicon { return "Operator needs a Mac with Apple silicon (M1 or later)." }
        if system.translated { return "Open Operator without Rosetta: Finder → Get Info → turn off “Open using Rosetta”." }
        if let gigabytes = system.gigabytes, gigabytes <= 8 {
            return "Apple silicon · \(gigabytes) GB memory. This works, but other apps may slow down while Operator writes."
        }
        return "Apple silicon" + (system.gigabytes.map { " · \($0) GB memory" } ?? "")
    }

    public static func microphone(allowed: Bool) -> String {
        allowed ? "Allowed. Operator listens only while you dictate."
            : "Operator listens only while you dictate. If no prompt appears, turn on Operator in System Settings → Privacy & Security → Microphone."
    }

    /// Allowed only with both: the shortcut (Input Monitoring, the hot keys) and Accessibility to paste.
    public static func keyboardAllowed(hotkey: Bool, accessibility: Bool) -> Bool { hotkey && accessibility }

    public static func keyboard(hotkey: Bool, accessibility: Bool) -> String {
        if hotkey { return accessibility ? "Allowed. Your shortcut works and Operator can paste." : "Your shortcut works. To paste, also allow Accessibility." }
        return "Lets Operator notice your shortcut and paste the text. Turn on Operator under Accessibility, then come back here."
    }

    public static func speechSize(_ sizes: ModelSizes) -> String {
        "\(sizes.size("cohere-transcribe")) + \(sizes.size("whisper-turbo"))"
    }

    public static func speech(_ model: SetupModelState, sizes: ModelSizes, language: DictationLanguage = .auto, voiceCommands: Bool = true) -> String {
        let whisper = voiceCommands
        let speechName = whisper ? Self.speechName : "Cohere Transcribe"
        let size = whisper ? speechSize(sizes) : sizes.size("cohere-transcribe")
        if model.loaded { return "\(speechName) \(whisper ? "are" : "is") ready." }
        if let error = model.error, !model.loading { return error }
        if model.loading, let progress = model.progress {
            return "Downloading \(speechName) (\(size)) · \(Int((progress * 100).rounded(.down)))%. This happens once."
        }
        if model.loading { return model.message }
        return "Required. \(speechName), \(size), downloaded once."
    }

    /// What the cleanup row shows.
    public enum Cleanup: Sendable, Equatable {
        /// Disabled by the user or the Qwen memory gate: no control, the reason in the detail.
        case off
        case ready, failed
        /// The bar fills with `percent` (0–100).
        case downloading(Double?)
        /// The bar sweeps.
        case loading
        /// Waits for the speech model: no control.
        case waiting
    }

    public static func cleanup(on: Bool, state: CleanupModelState?, speechLoaded: Bool) -> Cleanup {
        guard on else { return .off }
        switch (state?.model == "qwen35-4b") ? state?.state : nil {
        case .ready?: return .ready
        case .error?: return .failed
        case .downloading?: return .downloading(state?.percent)
        // Until the speech models are ready, Qwen3.5 4B waits for them (Onboarding.tsx).
        case .loading?, nil: return speechLoaded ? .loading : .waiting
        }
    }

    public static func cleanup(_ row: Cleanup, state: CleanupModelState?, sizes: ModelSizes, enabled: Bool = true) -> String {
        if !enabled { return "Off in Settings. Dictation works without model cleanup." }
        let size = sizes.size("qwen35-4b")
        switch row {
        case .off:
            return "Off on this Mac: Qwen3.5 4B needs about 4 GB of memory, so it runs only on Macs with 16 GB or more. Dictation works without it; Dictionary words are not checked."
        case .ready: return "\(cleanupName) is ready."
        case .failed: return state?.message.flatMap { $0.isEmpty ? nil : $0 } ?? "\(cleanupName) could not load."
        case .downloading(let percent):
            return "Downloading \(cleanupName) (\(size)) in the background" + (percent.map { " · \(Int($0.rounded(.down)))%" } ?? "") + ". You can dictate meanwhile."
        case .waiting:
            return "\(cleanupName) (\(size)) checks words that sound like your Dictionary words. It downloads after the speech model and turns on when it is ready."
        case .loading: return "Loading \(cleanupName)…"
        }
    }

    /// "Dictate once": the shortcut's own words, or where to choose one.
    public static func practice(done: Bool, shortcut: Shortcut) -> String {
        if done { return "Done. Your text is in the list of transcriptions." }
        let parts = shortcut.parts
        let finish = switch parts.start {
        case "Hold": "release it"
        case "Press": "press \(parts.key) again"
        default: "tap \(parts.key) once more"
        }
        return "Click in any text field. \(parts.start) \(parts.key), say a sentence, then \(finish)."
    }

    /// "Start using Operator" once this Mac, both permissions and the speech model are ready;
    /// "Skip for now" before.
    public static func ready(system: MacSystem?, microphone: Bool, hotkey: Bool, speechLoaded: Bool) -> Bool {
        (system?.supported ?? true) && microphone && hotkey && speechLoaded
    }

    /// A transcript that arrived after setup started counts as the practice dictation.
    public static func practised(_ runs: [Run], since: Date) -> Bool {
        runs.contains { run in run.mode != .routine && (Transcripts.date(run.created) ?? .distantPast) >= since }
    }
}
