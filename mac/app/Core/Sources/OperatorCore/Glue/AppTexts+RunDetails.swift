import Foundation

/// The transcript tooltip's speech route and post-processing lines (TranscriptList.tsx `routeLine`,
/// postProcessing.ts `cleanupLines`). Stored runs are only checked for id and text, so every field
/// here may be missing or of an older shape.
extension AppTexts {
    /// Detectors that transcripts' routes name (SpeechBrain and AmberNet were removed).
    static let detectorNames = ["whisper": "Whisper Turbo", "speechbrain": "SpeechBrain", "ambernet": "AmberNet", "off": "Off"]
    /// Post-processing models, including those offered before (they keep their names in old runs).
    static let cleanupNames = ["apple-foundation": "Apple Foundation Models", "qwen35-4b": "Qwen3.5 4B", "gemma4-e4b": "Gemma 4 E4B", "gemma4-e2b": "Gemma 4 E2B", "qwen-2b": "Qwen3.5 2B", "qwen-4b": "Qwen3 4B Instruct", "s1-mini": "S1-mini"]

    static func speechName(_ id: String) -> String { speechNames[id] ?? id }
    static func detectorName(_ id: String?) -> String { id.flatMap { detectorNames[$0] } ?? id ?? "" }
    static func cleanupName(_ id: String) -> String { cleanupNames[id] ?? id }

    /// "Cohere Transcribe · Dutch · detected by Whisper Turbo (96% of Cohere Transcribe's languages,
    /// live; raw: Dutch 95%, in-list 99%)"; older runs may name another model, detector or "set in
    /// Settings".
    public static func routeLine(_ route: StoredJSON, runLanguage: String?) -> String {
        let name = speechName(route["model"]?.string ?? "")
        let language = route["language"]?.string ?? ""
        let detected = route["detected"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        // Runs from the former Automatic speech model.
        if route["mode"]?.string == "automatic" {
            let code = language != "auto" && !language.isEmpty ? language : (runLanguage ?? detected ?? "auto")
            return "Automatic (old): \(name), \(languageName(code))"
        }
        let source = route["source"]?.string ?? ""
        if source == "fixed" { return "\(name) · \(languageName(language)) · set in Settings" }
        func percent(_ value: StoredJSON?) -> String { value?.number.map { "\(Int(($0 * 100).rounded()))%" } ?? "?" }
        let attempts = route["attempts"]?.array?.count ?? 0
        let tries = attempts > 1 ? ", \(attempts) tries" : ""
        let raw = route["raw"]?.string.flatMap { $0.isEmpty ? nil : $0 }
            .map { "; raw: \(languageName($0)) \(percent(route["rawProbability"])), in-list \(percent(route["mass"]))" } ?? ""
        let detector = detectorName(route["detector"]?.string)
        // In doubt: the previous dictation's language, else English; the unsure guess never decides.
        let unsure = detected.map { "\(detector) unsure: \(languageName($0)) \(percent(route["probability"]))\(tries)\(raw)" }
            ?? "\(detector) heard no language"
        if source == "previous" { return "\(name) · \(languageName(language)) · previous dictation's language (\(unsure))" }
        if source == "default" { return "\(name) · \(languageName(language)) · English (no earlier dictation; \(unsure))" }
        guard detected != nil else { return "\(name) · no speech to detect" }
        let when = ["live": "live", "pause": "at a pause", "stop": "at the stop"][source] ?? source
        return "\(name) · \(languageName(language)) · detected by \(detector) (\(percent(route["probability"])) of \(name)'s languages, \(when)\(tries)\(raw))"
    }

    /// The tooltip lines for a run's post-processing: the outcome and its time, a last part that
    /// ran out of time, Whisper's alternatives used, Qwen's decisions or edits, and the original.
    public static func cleanupLines(_ cleanup: StoredJSON) -> [String] {
        guard cleanup.object != nil else { return [] }
        let model = cleanup["model"]?.string ?? ""
        let name = cleanupName(model)
        let original = cleanup["original"]?.string
        let status = cleanup["status"]?.string ?? (original != nil ? "cleaned" : "")
        let changed = original != nil
        let outcome = [
            "cleaned": "Cleaned up (\(name))",
            "unchanged": "Checked by \(name), no changes",
            "kept": "Rewrite rejected (\(name) changed too much)",
            "timeout": "\(name) timed out",
            "skipped": "Cleanup skipped (\(name))",
            "unavailable": "\(name) unavailable; recognized text kept",
        ][status] ?? "Post-processing (\(name))"
        func time(_ seconds: Double) -> String { String(format: "%.2f s", seconds) }
        let seconds = cleanup["seconds"]?.number, stopSeconds = cleanup["stopSeconds"]?.number
        let timing: String = switch (seconds, stopSeconds) {
        case (nil, _): ""
        case (let seconds?, nil): " · \(time(seconds))"
        case (let seconds?, let stop?) where abs(seconds - stop) < 0.005: " · \(time(stop)) after stop"
        case (let seconds?, let stop?): " · \(time(seconds)), \(time(stop)) after stop"
        }
        var lines = [outcome + timing]
        if let message = cleanup["message"]?.string { lines.append(message) }
        for reason in (cleanup["reasons"]?.array ?? []) + (cleanup["layout"]?["reasons"]?.array ?? []) {
            if let text = reason.string { lines.append(text) }
        }
        // Runs from Operator Dev before 2026-10-02: the last part ran out of time after the stop.
        if cleanup["stopStatus"]?.string == "timeout", status != "timeout" {
            lines.append("Last part not cleaned (\(name) took too long after the stop)")
        }
        let alternatives = (cleanup["alternatives"]?.array ?? []).compactMap { item -> String? in
            guard let chosen = item["chosen"]?.string, let heard = item["heard"]?.string else { return nil }
            return "\(chosen) (Whisper: \(heard))"
        }
        if changed, !alternatives.isEmpty { lines.append("Whisper's alternative: \(alternatives.joined(separator: ", "))") }
        // Qwen's decisions ("Qwen: D3 code → T3 Code, kept Gwen"), or the model's edits in runs from
        // before decisions ("Qwen: Gwen → Qwen, orbit → Orbit").
        let label = model.hasPrefix("qwen") ? "Qwen" : name
        let decisions = (cleanup["decisions"]?.array ?? []).compactMap { item -> String? in
            guard let heard = item["heard"]?.string else { return nil }
            return item["chosen"]?.string.map { "\(heard) → \($0)" } ?? "kept \(heard)"
        }
        let edits = (cleanup["edits"]?.array ?? []).compactMap { item -> String? in
            guard let from = item["from"]?.string else { return nil }
            let to = item["to"]?.string ?? ""
            return "\(from) → \(to.isEmpty ? "(removed)" : to)"
        }
        if !decisions.isEmpty {
            lines.append("\(label): \(decisions.joined(separator: ", "))")
        } else if changed, !edits.isEmpty {
            lines.append("\(label): \(edits.joined(separator: ", "))")
        }
        if changed, let original { lines.append("Original: \(original)") }
        let diagnostics = (cleanup["diagnostics"]?.array ?? []) + (cleanup["layout"]?["diagnostics"]?.array ?? [])
        if !diagnostics.isEmpty {
            lines.append("Cleanup diagnostics saved locally in state/runs.json (this run’s cleanup field).")
            for diagnostic in diagnostics.prefix(3) {
                let operation = diagnostic["operation"]?.string ?? "cleanup"
                let reason = diagnostic["reason"]?.string ?? diagnostic["category"]?.string ?? "failed"
                let index = diagnostic["part"]?.number ?? 0
                let part = index >= 0 && index < 1e9 ? Int(index) + 1 : 1
                lines.append("\(operation), attempt \(part): \(reason)")
                let corrections = (diagnostic["corrections"]?.array ?? []).compactMap { item -> String? in
                    guard let heard = item["heard"]?.string, let chosen = item["chosen"]?.string else { return nil }
                    return "\(heard) → \(chosen)"
                }
                if !corrections.isEmpty { lines.append("Dictionary fixes retained in that attempt: " + corrections.joined(separator: ", ")) }
            }
        }
        return lines
    }
}
