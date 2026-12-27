import Foundation
import Observation

/// The transcript history: what the Transcriptions page and the menu-bar panel show, and where
/// the coordinator saves runs. Archive writes are serialized off the main actor; a failed write
/// keeps the recent text in memory and sets `saveError`. No store means no disk writes.
@MainActor
@Observable
public final class TranscriptHistory: DictationRunSink {
    public private(set) var runs: [Run]
    /// Refresh an open archive page even when deletion does not change the newest-100 cache.
    public private(set) var archiveDeletionRevision = 0
    public private(set) var suggestionRevision = 0
    /// Where each listed run went wrong, if marked. `.neither` means marked correct.
    public private(set) var faults: [String: TranscriptArchive.Fault.Source] = [:]
    /// A write failure stays visible for this launch; successful later writes do not hide lost evidence.
    public private(set) var saveError: String?
    @ObservationIgnored private let store: StateStore?
    @ObservationIgnored public private(set) var archive: TranscriptArchive?
    @ObservationIgnored private var writes: Task<Void, Never>?

    private final class EvidenceBatch {
        var rows: [(entry: TranscriptArchive.Entry, run: String)] = []
    }
    @ObservationIgnored private var evidenceBatch: EvidenceBatch?

    public init(store: StateStore?, runs: [Run]? = nil) {
        self.store = store
        self.runs = Transcripts.kept(runs ?? store?.runs() ?? [])
        if let store {
            do {
                let archive = try TranscriptArchive(stateFolder: store.folder)
                try archive.migrate(self.runs)
                try archive.recoverInterrupted()
                self.archive = archive
                self.runs = Transcripts.kept(try archive.page(limit: 100).runs)
            } catch { saveError = "Transcription archive could not be opened: \(error)" }
            refreshFaults()
        }
    }

    /// Dictations only: commands (`mode` routine) have their own page (Phase 3).
    public var dictations: [Run] { runs.filter { $0.mode != .routine } }

    // MARK: DictationRunSink

    public func save(_ record: DictationRunRecord) {
        guard !record.text.isJSBlank || record.review != nil else { return }
        let run = Run(record)
        update(Transcripts.adding(run, to: runs))
        persist { try $0.save(run) }
    }

    public func setDelivery(_ delivery: DictationDelivery, forRun id: String) {
        guard let index = runs.firstIndex(where: { $0.id == id }) else { return }
        var next = runs
        next[index].delivery = Run.Delivery(rawValue: delivery.rawValue)
        update(next)
        let run = next[index]
        persist { try $0.save(run) }
    }

    /// The newest dictation's language (not a command's, never "auto").
    public var previousLanguage: String? {
        runs.first { $0.mode != .routine && !($0.language ?? "").isEmpty && $0.language != "auto" }?.language
    }

    public func recordEvidence(_ evidence: HelperJSON, forRun id: String) {
        let entry = TranscriptArchive.Entry(id: evidence["id"]?.string ?? UUID().uuidString, fields: evidence.stored)
        guard let archive else { return }
        if let evidenceBatch {
            evidenceBatch.rows.append((entry, id))
            return
        }
        let batch = EvidenceBatch()
        batch.rows.append((entry, id))
        evidenceBatch = batch
        let previous = writes
        writes = Task {
            await previous?.value
            if evidenceBatch === batch { evidenceBatch = nil }
            let rows = batch.rows
            do { try await Task.detached(priority: .utility) { try archive.append(rows) }.value }
            catch { saveError = "Transcription archive could not be saved: \(error)" }
        }
    }

    public func beginReview(_ record: DictationRunRecord) {
        let run = Run(record)
        persist { try $0.begin(run) }
    }
    public func interruptReview(forRun id: String, reason: String) {
        persist { try $0.interrupt(id, reason: reason) }
    }
    public func discardReview(forRun id: String) {
        persist { archive in
            if try archive.run(id: id) == nil { try archive.delete(id) }
        }
    }

    /// Rereads the marks of the recent feed (startup, demo fixtures).
    public func refreshFaults() {
        guard let archive else { return }
        faults = (try? archive.faults(runs.map(\.id))) ?? [:]
    }
    /// Marks for archive pages beyond the recent feed.
    public func loadFaults(for runs: [Run]) async {
        guard let archive else { return }
        let ids = runs.map(\.id).filter { faults[$0] == nil }
        guard !ids.isEmpty, let found = try? await Task.detached(operation: { try archive.faults(ids) }).value else { return }
        faults.merge(found) { _, new in new }
    }
    /// The review and the list's "Mark as correct" both mark here, so every row stays current.
    public func markFault(_ id: String, source: TranscriptArchive.Fault.Source) async throws {
        await flush()
        guard let archive else { throw ArchiveError("Archive unavailable") }
        try await Task.detached { try archive.markFault(id, source: source) }.value
        faults[id] = source
        suggestionRevision &+= 1
    }

    public func saveCorrection(_ id: String, stage: TranscriptArchive.Correction.Stage,
                               draft: TranscriptReviewDraft, unchanged: Bool) async throws {
        guard let archive, let target = unchanged ? draft.original : draft.text else { throw ArchiveError("Correction unavailable") }
        try await Task.detached {
            var review: String?
            if stage == .recognition, !unchanged {
                let active = try archive.recognitionFaultIDs(id)
                if DictionarySuggestion.editedSpelling(draft, confirmed: draft.saved?.spellingReview.map(active.contains) ?? false) {
                    review = active.last
                } else if let saved = draft.saved, saved.target == target {
                    review = saved.spellingReview
                }
            }
            try archive.correct(id, stage: stage, target: target, approvedUnchanged: unchanged,
                                input: draft.input, inputSource: draft.inputSource,
                                spellingReview: review)
        }.value
        if stage == .recognition { suggestionRevision &+= 1 }
    }

    /// Keeps a correction the user made to pasted text, as evidence for Dictionary suggestions.
    /// Returns false when the transcription is missing or deleted, or no word changed.
    @discardableResult
    public func recordObservedEdit(runId id: String, pasted: String, edited: String, app: AppRef?) async throws -> Bool {
        // The run and its recognition evidence may still be on their way to the archive.
        await flush()
        guard let archive else { throw ArchiveError("Archive unavailable") }
        let saved = try await Task.detached {
            try archive.recordObservedEdit(runId: id, pasted: pasted, edited: edited, app: app)
        }.value
        if saved { suggestionRevision &+= 1 }
        return saved
    }

    public func dismiss(_ suggestion: DictionarySuggestion) async throws {
        guard let archive else { throw ArchiveError("Archive unavailable") }
        try await Task.detached { try archive.dismiss(suggestion) }.value
        suggestionRevision &+= 1
    }

    public func recordingSaveFailed(_ message: String) { saveError = message }

    /// Awaited by review pages and tests, never by paste.
    public func flush() async {
        evidenceBatch = nil
        await writes?.value
    }

    public func delete(_ id: String) async throws {
        await flush()
        if let archive { try await Task.detached { try archive.delete(id) }.value }
        runs.removeAll { $0.id == id }
        faults[id] = nil
        archiveDeletionRevision &+= 1
        suggestionRevision &+= 1
        if let store { _ = try await Task.detached { [runs] in try store.save(runs: runs) }.value }
    }

    private func persist(_ operation: @escaping @Sendable (TranscriptArchive) throws -> Void) {
        guard let archive else { return }
        evidenceBatch = nil
        let previous = writes
        writes = Task { [weak self] in
            await previous?.value
            do { try await Task.detached(priority: .utility) { try operation(archive) }.value }
            catch { self?.saveError = "Transcription archive could not be saved: \(error)" }
        }
    }

    private func update(_ next: [Run]) {
        runs = Transcripts.kept(next)
        // The archive is authoritative. runs.json remains only a legacy import source;
        // writing every stage into a newest-100 JSON array would multiply stop-time I/O.
    }

}

/// The Dictionary: the words, the switch and the app tags, saved to `dictionary.json` on every
/// change. It gives the coordinator each recording's words.
@MainActor
@Observable
public final class DictionaryModel: DictationWordSource {
    public private(set) var state: DictionaryState
    /// A refused change ("The dictionary holds up to 300 words.") or a failed write.
    public var note: String?
    @ObservationIgnored private let store: StateStore?

    public init(store: StateStore?, state: DictionaryState? = nil) {
        self.store = store
        self.state = state ?? store?.dictionary() ?? DictionaryState()
    }

    public var enabled: Bool {
        get { state.enabled }
        set {
            guard newValue != state.enabled else { return }
            var next = state
            next.enabled = newValue
            update(next)
        }
    }

    /// The words in order.
    public var terms: [String] { DictionaryWords.terms(state.words) }

    /// The app IDs a word is limited to; empty for every app.
    public func apps(of term: String) -> [String] { DictionaryWords.appsOf(state.apps, term) }
    /// An app's display name, from the tags.
    public func appName(_ id: String) -> String { state.apps.names[id] ?? id }

    /// The token field's new list: new words are added for every app, missing ones removed
    /// (from all their apps). Order and spelling of kept words stay.
    public func setTerms(_ next: [String]) {
        let current = terms
        let keys = Set(next.map { $0.lowercased() })
        var text = state.words
        var apps = state.apps
        for term in current where !keys.contains(term.lowercased()) {
            let change = DictionaryWords.removeTerm(text, apps, scope: nil, term)
            text = change.text
            apps = change.apps
        }
        let existing = Set(DictionaryWords.terms(text).map { $0.lowercased() })
        let added = next.filter { !existing.contains($0.lowercased()) }
        if !added.isEmpty {
            switch DictionaryWords.addTerms(text, apps, scope: nil, added) {
            case .success(let change):
                text = change.text
                apps = change.apps
                note = change.note
            case .failure(let error):
                note = error.message
            }
        } else {
            note = nil
        }
        guard text != state.words || apps != state.apps else { return }
        var state = self.state
        state.words = text
        state.apps = apps
        update(state)
    }

    // MARK: DictationWordSource

    public func recordingWords(appId: String?) -> [String] {
        DictionaryWords.wordsFor(state.words, state.apps, appId: appId)
    }

    public func appTerms(appId: String) -> [String] {
        DictionaryWords.termsIn(state.words, state.apps, scope: appId)
    }

    public func wordDetails(_ words: [String]) -> [String: DictionaryDetail] {
        DictionaryWords.detailsFor(words, state.details)
    }

    /// Recheck the evidence and scope before saving. One atomic write keeps the
    /// word or phrase, its app and its variant together even when storage is unavailable.
    public func accept(_ suggestion: DictionarySuggestion, from history: TranscriptHistory) async throws {
        guard let archive = history.archive, let store else { throw ArchiveError("Dictionary or archive unavailable.") }
        let revision = history.suggestionRevision
        let snapshot = state
        let current = try await Task.detached { try archive.dictionarySuggestions(in: snapshot) }.value
        guard state == snapshot, history.suggestionRevision == revision, current.contains(suggestion) else {
            throw ArchiveError("This suggestion has changed.")
        }
        var next = state
        if suggestion.isNewWord || suggestion.newPhraseIn != nil {
            let change = try DictionaryWords.addTerms(next.words, next.apps, scope: suggestion.addedIn, [suggestion.term]).get()
            next.words = change.text
            next.apps = change.apps
        }
        // A new word can be right except for its case: then there is no mishearing to add.
        let key = DictionaryWords.key(suggestion.term)
        if suggestion.heard != key {
            var detail = next.details[key] ?? DictionaryDetail()
            guard detail.soundsLike.count < DictionaryDetail.variantLimit else {
                throw ArchiveError("“\(suggestion.term)” holds up to \(DictionaryDetail.variantLimit) spellings.")
            }
            detail.soundsLike.append(suggestion.heard)
            next.details[key] = detail
        }
        try store.save(next)
        state = next
        note = nil
    }

    /// Saves a new state (the page's edits, `DictionaryEditing.swift`).
    func update(_ next: DictionaryState) {
        state = next
        guard let store else { return }
        do { try store.save(next) } catch { note = "The dictionary could not be saved: \(error)" }
    }
}
