import Foundation

/// Setup caches files for enabled features. Only models needed for inference stay in memory.
final class SpeechResidency {
    private(set) var models: [String] = []

    private func required(_ model: String, includeWhisper: Bool) -> [String] {
        [model] + (model != SpeechRouting.whisper && includeWhisper ? [SpeechRouting.whisper] : [])
    }

    func configure(model: String, detector: String, voiceCommands: Bool, needsPrints: Bool, prepare: (String) throws -> Void,
                   load: (String) throws -> Void, unload: (String) -> Void) throws {
        let detects = detector == LanguageDetection.whisper
        let files = required(model, includeWhisper: detects)
        let wanted = required(model, includeWhisper: detects)
        for key in models where !wanted.contains(key) { unload(key) }
        models.removeAll { !wanted.contains($0) }
        // Finish required downloads before initializing models. A failed load remains retryable;
        // models already loaded stay resident and are never initialized twice.
        for key in files where !models.contains(key) { try prepare(key) }
        for key in wanted where !models.contains(key) {
            try load(key)
            models.append(key)
        }
    }

    /// Loads a resident model again (another engine, or after a load that failed). The model is not resident
    /// while it loads: when `load` throws, the next `configure` loads it.
    func reload(_ key: String, load: (String) throws -> Void) rethrows {
        guard let index = models.firstIndex(of: key) else { return }
        models.remove(at: index)
        try load(key)
        models.insert(key, at: index)
    }

    /// A retained command encoder must never cause detection during a fixed-language warm-up.
    func warm(language: String, detect: () -> Void, transcribe: () -> Void) {
        if language == "auto", models.contains(SpeechRouting.whisper) { detect() }
        if models.contains(where: SpeechRouting.isCohere) { transcribe() }
    }

    func clear(unload: (String) -> Void) {
        for key in models { unload(key) }
        models = []
    }
}
