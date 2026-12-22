import Foundation

/// Private per-recording evidence. Installed only while the worker handles a dictation on its
/// serial work queue; warm-ups and commands have no sink. No text is sent to stderr or status.
/// Entries are streamed to the archive rather than capped like failure diagnostics.
enum ReviewTrace {
    static var sink: (([String: Any]) -> Void)?
    /// Whether a record would be kept: callers skip building costly fields (prompt tokens) without it.
    static var isRecording: Bool { sink != nil }
    /// One formatter for every record (ISO8601DateFormatter formats safely from any thread).
    private static let created = ISO8601DateFormatter()
    static func record(_ stage: String, kind: String = "model", status: String = "completed", _ fields: [String: Any] = [:]) {
        guard let sink else { return }
        var entry = fields
        entry["id"] = UUID().uuidString
        entry["stage"] = stage; entry["kind"] = kind; entry["status"] = status
        entry["created"] = created.string(from: Date())
        sink(entry)
    }
}
