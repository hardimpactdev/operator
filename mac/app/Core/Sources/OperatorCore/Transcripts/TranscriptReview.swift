import Foundation

/// An editor is a draft, never an approval. Formatting carries its own frozen input pair.
public struct TranscriptReviewDraft: Sendable {
    public let original: String?
    public var text: String
    public var input: String?
    public var inputSource: String?
    public private(set) var saved: TranscriptArchive.Correction?
    private var originalInput: String?
    private var originalInputSource: String?

    public init(original: String?, saved: TranscriptArchive.Correction? = nil, input: String? = nil, inputSource: String? = nil) {
        self.original = original
        self.saved = saved
        text = saved?.target ?? original ?? ""
        self.input = saved == nil ? input : saved?.input
        self.inputSource = saved == nil ? inputSource : saved?.inputSource
        originalInput = input
        originalInputSource = inputSource
    }
    public var isDirty: Bool {
        text != (saved?.target ?? original ?? "") || input != (saved == nil ? originalInput : saved?.input)
            || inputSource != (saved == nil ? originalInputSource : saved?.inputSource)
    }
    public var status: String {
        if isDirty { return "Unsaved changes" }
        guard let saved else { return "Not reviewed" }
        return saved.approvedUnchanged ? "Approved unchanged" : "Correction approved"
    }
    /// A save acknowledges exactly its captured target/input. It never resets a newer draft.
    public mutating func didSave(_ correction: TranscriptArchive.Correction) { saved = correction }

    /// Formatting is judged against the best known recognition: the latest saved recognition
    /// review, else the original. Otherwise a speech error reads as a formatting error.
    public static func formattingInput(original: String?, recognition: TranscriptArchive.Correction?) -> (input: String?, source: String?) {
        if let recognition { return (recognition.target, "recognition-correction:\(recognition.id)") }
        return (original, original == nil ? nil : "recognition-assembly")
    }
    /// Moves an unsaved formatting review onto newer recognition and keeps the typed text.
    /// A saved review, or an input the user chose by hand, stays as it is.
    public mutating func follow(input: String?, inputSource: String?) {
        guard saved == nil, self.input == originalInput, self.inputSource == originalInputSource else { return }
        self.input = input; self.inputSource = inputSource
        originalInput = input; originalInputSource = inputSource
    }
}

/// Stored measurements have different scopes. Never add these rows together: live work,
/// retries and layout can overlap. No missing measurement is replaced with zero.
public enum TranscriptReviewTimings {
    public struct Measurement: Identifiable, Equatable, Sendable {
        public var label: String
        public var seconds: Double?
        public var note: String
        public var id: String { label }
        public var value: String { seconds.map { String(format: "%.2f s", $0) } ?? "Not recorded" }
    }
    public static func valid(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value >= 0 else { return nil }; return value
    }
    public static func summary(_ run: Run) -> [Measurement] {
        [Measurement(label: "Recording", seconds: valid(run.duration), note: "Audio length, not processing time."),
         Measurement(label: "Stop to result · worker", seconds: valid(run.extra["workerStopSeconds"]?.number),
                     note: "From the worker receiving Stop to its result, including queued work. Excludes capture transfer and paste."),
         Measurement(label: "Final worker request", seconds: valid((run.extra["workerRequestSeconds"] == nil ? run.seconds : run.extra["workerRequestSeconds"]?.number)),
                     note: "Elapsed final request handling, including recognition and cleanup after queued work. Earlier live work is excluded.")]
    }
    public static func stages(_ run: Run) -> [Measurement] {
        let cleanup = run.cleanup
        return [Measurement(label: "Cleanup work · all parts", seconds: valid(cleanup?["seconds"]?.number),
                            note: "Recorded sum of retained part processing times, including live parts; not overall elapsed time."),
                Measurement(label: "Cleanup work · after Stop", seconds: valid(cleanup?["stopSeconds"]?.number),
                            note: "Retained parts processed during the final request; a subset of cleanup work."),
                Measurement(label: "Layout work · all calls", seconds: valid(cleanup?["layout"]?["seconds"]?.number),
                            note: "Recorded layout call work, including live calls; not an overall total."),
                Measurement(label: "Layout · after Stop", seconds: valid(cleanup?["layout"]?["stopSeconds"]?.number),
                            note: "Elapsed final layout handling; do not add to all-call work.")]
    }
}
