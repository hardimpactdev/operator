import Foundation

/// The last completed dictation's screen context, as the speech worker reported it with the
/// result (`screenContext`: counts, the reason, the source, and locally archived review context including the OCR text, the
/// chosen words and the Qwen reference). Settings → Screen context shows it; `/status`
/// carries only the counts (port of App.tsx's `ContextInfo` and `contextStatus`).
public struct ScreenContextReport: Sendable, Equatable {
    public var tokens: Int
    public var promptTokens: Int
    public var reason: String
    /// The screen terms placed in Qwen's Reference line.
    public var text: String
    /// Qwen's Reference line, Dictionary words included.
    public var prompt: String
    /// Where the text came from, such as "Screenshot OCR, nearest to caret".
    public var source: String
    /// The text read from the screen (at most 8,000 characters).
    public var capturedText: String

    public init(tokens: Int = 0, promptTokens: Int = 0, reason: String = "", text: String = "", prompt: String = "",
                source: String = "", capturedText: String = "") {
        self.tokens = tokens; self.promptTokens = promptTokens; self.reason = reason; self.text = text
        self.prompt = prompt; self.source = source; self.capturedText = capturedText
    }

    /// The worker's `screenContext` object; nil for anything else (no context this session).
    public init?(_ json: HelperJSON?) {
        guard let object = json?.object else { return nil }
        self.init(tokens: object["tokens"]?.int ?? 0, promptTokens: object["promptTokens"]?.int ?? 0,
                  reason: object["reason"]?.string ?? "", text: object["text"]?.string ?? "",
                  prompt: object["prompt"]?.string ?? "", source: object["source"]?.string ?? "",
                  capturedText: object["capturedText"]?.string ?? "")
    }

    /// The disclosure shows only when there is a prompt or captured text to look at.
    public var hasPreview: Bool { !prompt.isEmpty || !capturedText.isEmpty }
    public var sourceDetail: String? { source.isEmpty ? nil : "Source: \(source)" }
    public var capturedField: String { capturedText.isEmpty ? "No text captured" : capturedText }
    public var wordsField: String { text.isEmpty ? "None" : text }

    /// The footer's last sentence.
    public static func status(_ report: ScreenContextReport?) -> String {
        guard let report else { return "Nothing captured yet this session." }
        if report.tokens > 0 {
            return "Last dictation used \(report.tokens) screen tokens (\(report.promptTokens) reference tokens)."
        }
        switch report.reason {
        case "budget_full": return "Last dictation: screen terms exceeded the screen budget."
        case "filtered": return "Last dictation: the screen had no usable words or phrases."
        case "rewrite_disabled": return "Last dictation: Sentence rewrite was off."
        case "cleanup_unavailable": return "Last dictation: Qwen cleanup was unavailable or off."
        case "silent_audio": return "Last recording had no speech."
        default: return "Last dictation used no screen context."
        }
    }
}

/// Settings → Screen context's texts (App.tsx 1717–1726).
public enum ScreenContextTexts {
    public static let title = "Use screen context"
    public static let detail = "Reads the window you dictate into to help with names"
    public static let permissionTitle = "Screen recording permission"
    public static func permissionDetail(allowed: Bool) -> String {
        allowed ? "Allowed. Turn off in System Settings." : "Needed to read the focused window"
    }
    public static func footer(on: Bool, report: ScreenContextReport?) -> String? {
        on ? "Text stays on this Mac and secure fields are skipped. Turn this off for sensitive content. \(ScreenContextReport.status(report))" : nil
    }
    public static let previewTitle = "Last context sent to Qwen"
    public static let capturedLabel = "Text read from the screen"
    public static let wordsLabel = "Words chosen"
    public static let promptLabel = "Reference, including Dictionary"
    public static let previewNote = "This preview changes with the next dictation. Relevant context is saved privately with each transcription for review."
}

extension DictationCoordinator {
    /// The last dictation's screen context, for Settings.
    public var screenContextReport: ScreenContextReport? { ScreenContextReport(lastScreenContext) }

    /// The debug demo shows a made-up context without running a dictation.
    @_spi(Demo) public func showScreenContext(_ report: HelperJSON?) { lastScreenContext = report }
}
