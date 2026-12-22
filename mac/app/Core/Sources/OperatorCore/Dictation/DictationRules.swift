import Foundation

/// The pure parts of the coordinator (helpers in src/App.tsx and src/postProcessing.ts).
public enum DictationRules {
    /// Seconds of recording after which Escape transcribes into the history instead of dropping.
    public static let keepCancelledSeconds: Double = 20
    /// Speech worker restarts one dictation survives (operator-native keeps its audio meanwhile).
    public static let maxSpeechRestarts = 3
    /// `/dictate-stop` answers 504 after this many seconds without a paste.
    public static let completionTimeout: Double = 119
    /// Ended caller sessions keep their transcript this long, at most this many of them.
    public static let sessionKeepSeconds: Double = 300
    public static let sessionKeepCount = 32
    /// Test connection gives up waiting for the worker after this many seconds.
    public static let serverTestTimeout: Double = 20

    /// The app (and browser page) focused when recording started (`recordingPlace`). Operator itself
    /// is never a destination.
    public static func recordingPlace(_ context: HelperJSON?, product: DictationProduct) -> (appId: String?, appName: String?, place: String?) {
        guard let appId = context?["appId"]?.string, !appId.isEmpty, !appId.hasPrefix(product.bundleIDPrefix) else { return (nil, nil, nil) }
        let appName = context?["appName"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        var place: String?
        if context?["browser"]?.bool == true, let title = context?["pageTitle"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            place = String(title.prefix(120))
        }
        return (appId, appName, place)
    }

    /// Whether this dictation gets the layout pass: Sentence rewrite on, and the setting covers the
    /// app it goes to (`wantsLayout`).
    public static func wantsLayout(_ context: HelperJSON?, settings: DictationSettings, product: DictationProduct) -> Bool {
        guard settings.rewrite, settings.layout != .off else { return false }
        if settings.layout == .everywhere { return true }
        guard let appId = recordingPlace(context, product: product).appId else { return false }
        return settings.layoutApps.contains(appId)
    }

    /// The app being dictated into and its own Dictionary words, for Qwen's decisions (`decisionApp`).
    @MainActor
    public static func decisionApp(_ context: HelperJSON?, settings: DictationSettings, product: DictationProduct,
                                   words: DictationWordSource) -> (app: DecisionApp?, appTerms: [String]?) {
        let place = recordingPlace(context, product: product)
        guard let appId = place.appId, let appName = place.appName else { return (nil, nil) }
        let app = DecisionApp(name: appName, id: appId, category: context?["appCategory"]?.string ?? "", title: context?["pageTitle"]?.string ?? "")
        return (app, settings.dictionaryEnabled ? words.appTerms(appId: appId) : [])
    }

    /// What a run keeps of a result's post-processing (`runCleanup`): nil unless the model ran.
    public static func runCleanup(_ cleanup: HelperJSON?) -> HelperJSON? {
        guard let cleanup = cleanup?.object, let model = cleanup["model"]?.string, !model.isEmpty,
              let status = cleanup["status"]?.string,
              ["cleaned", "unchanged", "kept", "timeout"].contains(status)
                || (status == "skipped" && cleanup["diagnostics"]?.array != nil) else { return nil }
        let cleaned = status == "cleaned"
        if cleaned && cleanup["original"]?.string == nil { return nil }
        let changed = cleanup["original"]?.string != nil
        var run: [String: HelperJSON] = ["model": .string(model), "status": .string(status)]
        for key in ["seconds", "stopSeconds"] where cleanup[key]?.double != nil { run[key] = cleanup[key] }
        if cleanup["diagnostics"]?.array != nil || cleanup["layout"]?["diagnostics"]?.array != nil {
            if let message = cleanup["message"]?.string { run["message"] = .string(message) }
            if let reasons = cleanup["reasons"]?.array { run["reasons"] = .array(reasons.filter { $0.string != nil }) }
            if let layout = cleanup["layout"]?.object {
                var kept: [String: HelperJSON] = [:]
                for key in ["calls", "seconds", "stopSeconds", "rejected"] where layout[key]?.double != nil { kept[key] = layout[key] }
                if let reasons = layout["reasons"]?.array { kept["reasons"] = .array(reasons.filter { $0.string != nil }) }
                kept.merge(cleanupDiagnostics(layout)) { _, new in new }
                run["layout"] = .object(kept)
            }
        }
        run.merge(cleanupDiagnostics(cleanup)) { _, new in new }
        if changed { run["original"] = cleanup["original"] }
        if let stopStatus = cleanup["stopStatus"], stopStatus.string != nil { run["stopStatus"] = stopStatus }
        if changed, let edits = cleanup["edits"]?.array, !edits.isEmpty {
            run["edits"] = .array(edits.compactMap { edit in
                guard let from = edit["from"]?.string, let to = edit["to"]?.string else { return nil }
                var kept: [String: HelperJSON] = ["from": .string(from), "to": .string(to)]
                if let scope = edit["scope"]?.string, scope == "global" || scope == "local" { kept["scope"] = .string(scope) }
                return .object(kept)
            })
        }
        if let decisions = cleanup["decisions"]?.array, !decisions.isEmpty {
            run["decisions"] = .array(decisions.compactMap { decision in
                guard let heard = decision["heard"]?.string else { return nil }
                var kept: [String: HelperJSON] = ["heard": .string(heard)]
                if let chosen = decision["chosen"]?.string { kept["chosen"] = .string(chosen) }
                return .object(kept)
            })
        }
        if changed, let applied = cleanup["alternatives"]?["applied"]?.array, !applied.isEmpty {
            run["alternatives"] = .array(applied.map { .object(["heard": $0["heard"] ?? .null, "chosen": $0["chosen"] ?? .null]) })
        }
        return .object(run)
    }

    /// Defense in depth at the worker/history boundary. No arbitrary framework error payloads.
    static func cleanupDiagnostics(_ json: [String: HelperJSON]) -> [String: HelperJSON] {
        guard let entries = json["diagnostics"]?.array else { return [:] }
        let bounded = entries.prefix(16).compactMap { entry -> HelperJSON? in
            guard let value = entry.object, value["category"]?.string != nil else { return nil }
            var out: [String: HelperJSON] = [:]
            var truncated = value["truncated"]?.bool ?? false
            for key in ["request", "model", "operation", "category", "reason", "source", "modelInput", "attemptedResponse", "kept"] {
                if let text = value[key]?.string {
                    let limit = ["source", "modelInput", "attemptedResponse", "kept"].contains(key) ? 4096 : 512
                    truncated = truncated || text.count > limit
                    out[key] = .string(String(text.prefix(limit)))
                }
            }
            for key in ["part", "seconds"] where value[key]?.double != nil { out[key] = value[key] }
            out["truncated"] = .bool(truncated)
            out["corrections"] = .array((value["corrections"]?.array ?? []).prefix(32).compactMap { correction in
                guard let heard = correction["heard"]?.string, let chosen = correction["chosen"]?.string else { return nil }
                return .object(["heard": .string(String(heard.prefix(160))), "chosen": .string(String(chosen.prefix(160)))])
            })
            return .object(out)
        }
        return ["diagnostics": .array(bounded), "diagnosticsOmitted": .number(Double(max(0, json["diagnosticsOmitted"]?.int ?? 0) + max(0, entries.count - 16)))]
    }

    /// Whether a result offered Whisper's alternatives, and whether its text uses one (`alternativeCounts`).
    public static func alternativeCounts(_ cleanup: HelperJSON?) -> (offered: Bool, applied: Bool) {
        let offered = !(cleanup?["alternatives"]?["offered"]?.array?.isEmpty ?? true)
        let applied = ["cleaned", "timeout"].contains(cleanup?["status"]?.string ?? "") && !(cleanup?["alternatives"]?["applied"]?.array?.isEmpty ?? true)
        return (offered, applied)
    }

    /// JavaScript's `toISOString`: UTC with milliseconds.
    public static func isoString(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt))
    }
}
