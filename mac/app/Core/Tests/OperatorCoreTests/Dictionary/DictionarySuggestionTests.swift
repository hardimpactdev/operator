import Foundation
import Testing
@testable import OperatorCore

@MainActor
struct DictionarySuggestionTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let editor = AppRef(id: "test.editor", name: "Editor")
    private var state: DictionaryState {
        var value = DictionaryState(words: "Hauzer\nVite", apps: DictionaryApps(
            names: [editor.id: editor.name], words: ["hauzer": [editor.id], "vite": [editor.id]]))
        value.details["hauzer"] = DictionaryDetail(note: "Our project", soundsLike: ["houser"])
        return value
    }

    private func run(_ id: String, _ raw: String = "Open Hauser") -> Run {
        var item = Run(id: id, text: "Delivered text", mode: .dictation, appId: editor.id, appName: editor.name)
        item.extra["recognition"] = .string(raw)
        return item
    }

    private func review(_ history: TranscriptHistory, _ id: String, _ text: String = "Open Hauzer") async throws {
        let detail = try #require(try history.archive?.detail(id))
        try await history.markFault(id, source: .recognition)
        var draft = TranscriptReviewDraft(original: detail.run.extra["recognition"]?.string,
                                          saved: detail.corrections.last { $0.stage == .recognition })
        draft.text = text
        try await history.saveCorrection(id, stage: .recognition, draft: draft, unchanged: false)
    }

    @Test func offersOnlyAfterTwoRecordingsAndPersistsOnlyOnAcceptance() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = StateStore(folder: folder)
        let history = TranscriptHistory(store: store, runs: [run("a"), run("b", "Try HAUSER.")])
        let archive = try #require(history.archive)
        let dictionary = DictionaryModel(store: store, state: state)
        try await review(history, "a")
        try await review(history, "a")
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
        try await review(history, "b", "Try Hauzer!")
        let proposals = try archive.dictionarySuggestions(in: state)
        let item = try #require(proposals.first)
        #expect(proposals.count == 1 && item.count == 2)
        #expect(item.term == "Hauzer" && item.heard == "hauser" && item.apps == [editor.id])
        #expect(dictionary.state == state)
        #expect(store.dictionary().words.isEmpty)
        try await dictionary.accept(item, from: history)
        var expected = state
        expected.details["hauzer"]?.soundsLike.append("hauser")
        #expect(DictionaryModel(store: store).state == expected)
        #expect(try archive.dictionarySuggestions(in: dictionary.state).isEmpty)
        #expect(try archive.detail("a")?.run.text == "Delivered text")
    }

    @Test func ignoresHistoricalEditsDraftsFormattingAndUnchangedApprovals() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: [run("a"), run("b")])
        let archive = try #require(history.archive)
        try await review(history, "a")
        try await history.markFault("b", source: .both)
        try archive.correct("b", stage: .recognition, target: "Open Hauzer", approvedUnchanged: false)
        let previous = try #require(try archive.detail("b")?.corrections.last)
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
        var draft = TranscriptReviewDraft(original: "Open Hauser", saved: previous)
        try await history.saveCorrection("b", stage: .recognition, draft: draft, unchanged: false)
        draft.text = "Open HAUZER!"
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
        try await history.saveCorrection("b", stage: .recognition, draft: draft, unchanged: false)
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
        try await history.saveCorrection("b", stage: .recognition, draft: draft, unchanged: true)
        draft.input = "Open Hauser"
        try await history.saveCorrection("b", stage: .formatting, draft: draft, unchanged: false)
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
        #expect(try archive.detail("b")?.corrections.last?.input == "Open Hauser")
    }

    @Test func withdrawnEvidenceBlocksStaleAcceptance() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = StateStore(folder: folder)
        let history = TranscriptHistory(store: store, runs: [run("a"), run("b"), run("c")])
        let archive = try #require(history.archive)
        let dictionary = DictionaryModel(store: store, state: state)
        try await review(history, "a")
        try await review(history, "b")
        try await history.markFault("b", source: .both)
        let item = try #require(try archive.dictionarySuggestions(in: state).first)
        try await history.markFault("b", source: .neither)
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
        try await history.markFault("b", source: .recognition)
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
        try await review(history, "c")
        #expect(try archive.dictionarySuggestions(in: state).count == 1)
        try await review(history, "c", "Open a file")
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
        try await review(history, "c")
        try await history.delete("a")
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
        await #expect(throws: ArchiveError.self) { try await dictionary.accept(item, from: history) }
        #expect(dictionary.state == state)
    }

    @Test func fixingAnUnrelatedWordDoesNotEndorseAnOldSpelling() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: [run("a"), run("b")])
        let archive = try #require(history.archive)
        try await review(history, "a")
        try archive.correct("b", stage: .recognition, target: "Close Hauzer", approvedUnchanged: false)
        try await review(history, "b", "Open Hauzer")
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
    }

    @Test func dismissalIsLocalAndSurvivesRestart() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = StateStore(folder: folder)
        let history = TranscriptHistory(store: store, runs: [run("a"), run("b")])
        let archive = try #require(history.archive)
        try await review(history, "a")
        try await review(history, "b")
        let item = try #require(try archive.dictionarySuggestions(in: state).first)
        try await history.dismiss(item)
        let reopened = try TranscriptArchive(stateFolder: folder)
        #expect(try reopened.dictionarySuggestions(in: state).isEmpty)
        #expect(try reopened.detail("a")?.corrections.count == 1)
        #expect(store.dictionary().words.isEmpty)
    }

    @Test func repeatedPhraseStaysInItsApp() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = StateStore(folder: folder)
        let history = TranscriptHistory(store: store, runs: [run("a", "Run feed dev server"), run("b", "Start feed dev server.")])
        let archive = try #require(history.archive)
        try await review(history, "a", "Run Vite dev server")
        try await review(history, "b", "Start Vite dev server.")
        let items = try archive.dictionarySuggestions(in: state)
        let item = try #require(items.first)
        #expect(items.count == 1 && item.newPhraseIn == editor)
        #expect(item.heard == "feed dev server" && item.term == "Vite dev server")
        let dictionary = DictionaryModel(store: store, state: state)
        try await dictionary.accept(item, from: history)
        #expect(dictionary.recordingWords(appId: editor.id).contains("Vite dev server"))
        #expect(!dictionary.recordingWords(appId: "other").contains("Vite dev server"))
        #expect(dictionary.state.details["vite"] == nil)
        #expect(store.dictionary().details["vite dev server"]?.soundsLike == ["feed dev server"])
        #expect(try archive.dictionarySuggestions(in: dictionary.state).isEmpty)
    }

    @Test func missingSpeechInterruptedAndCommandRecordsNeverCount() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var missing = run("missing")
        missing.extra["recognition"] = nil
        var interrupted = run("interrupted")
        interrupted.extra["interrupted"] = .bool(true)
        var command = run("command")
        command.mode = .routine
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: [run("a"), missing, interrupted, command])
        let archive = try #require(history.archive)
        #expect(try archive.detail("command") == nil)
        for id in ["a", "missing", "interrupted"] { try await review(history, id) }
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
    }

    private func repeated(_ original: String, _ corrected: String) -> [DictionarySuggestion.Evidence] {
        ["a", "b"].map { .init(run: $0, app: editor, original: original, corrected: corrected) }
    }

    @Test func ignoresUnsafeAndNonLexicalChanges() {
        for (original, corrected) in [("HAUZER!", "Hauzer"), ("V", "Vite"), ("Open", "Open Hauzer"),
                                      ("Go hauser today", "Try Hauzer tomorrow"), ("Hauser", "Unknown"),
                                      ("one two three four", "Vite"), ("123", "Vite"),
                                      ("design. Kit", "Hauzer"), ("houser", "Hauzer"), ("Vite", "Hauzer")] {
            #expect(DictionarySuggestion.proposals(repeated(original, corrected), in: state).isEmpty,
                    "Unexpected proposal for \(original) → \(corrected)")
        }
    }

    @Test func checksScopeCapacityAndConflicts() {
        let rows = repeated("Hauser", "Hauzer")
        var other = state
        other.apps.words["hauzer"] = ["other"]
        #expect(DictionarySuggestion.proposals(rows, in: other).isEmpty)
        other = state
        other.enabled = false
        #expect(DictionarySuggestion.proposals(rows, in: other).isEmpty)
        other = state
        other.details["hauzer"] = DictionaryDetail(soundsLike: (0..<8).map { "alias\($0)" })
        #expect(DictionarySuggestion.proposals(rows, in: other).isEmpty)
        other = state
        other.details["vite"] = DictionaryDetail(soundsLike: ["Hauser"])
        #expect(DictionarySuggestion.proposals(rows, in: other).isEmpty)
        let conflicting = rows + repeated("Hauser", "Vite").map {
            DictionarySuggestion.Evidence(run: "new" + $0.run, app: editor, original: $0.original, corrected: $0.corrected)
        }
        #expect(DictionarySuggestion.proposals(conflicting, in: state).isEmpty)
    }

    @Test func choosesTheWholeExistingPhrase() throws {
        let dictionary = DictionaryState(words: "Vite\nVite dev server")
        let rows = repeated("Run V dev server", "Run Vite dev server")
        let item = try #require(DictionarySuggestion.proposals(rows, in: dictionary).first)
        #expect(item.heard == "v dev server" && item.term == "Vite dev server" && item.newPhraseIn == nil)
        #expect(DictionarySuggestion.proposals(repeated("V. Dev server", "Vite dev server"), in: dictionary).isEmpty)
    }

    @Test func onlyOffersNarrowPhrasesForRepeatedLettersAndMergedWords() throws {
        for variant in ["V dev server", "VDEV server"] {
            let rows = repeated("Run " + variant, "Run Vite dev server")
            let items = DictionarySuggestion.proposals(rows, in: state)
            let item = try #require(items.first)
            #expect(items.count == 1 && item.term == "Vite dev server")
            #expect(item.heard == variant.lowercased() && item.newPhraseIn == editor)
        }
        #expect(DictionarySuggestion.proposals(repeated("V dev", "Vite dev"), in: state).isEmpty)
        let names = repeated("V Cloud Tools", "Vite Cloud Tools")
        #expect(DictionarySuggestion.proposals(names, in: state).first?.term == "Vite Cloud Tools")
    }

    @Test func failedWriteLeavesDictionaryAndSuggestionAlone() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = StateStore(folder: folder)
        let history = TranscriptHistory(store: store, runs: [run("a"), run("b")])
        let archive = try #require(history.archive)
        try await review(history, "a")
        try await review(history, "b")
        let item = try #require(try archive.dictionarySuggestions(in: state).first)
        let dictionary = DictionaryModel(store: store, state: state)
        try FileManager.default.createDirectory(at: store.url(.dictionary), withIntermediateDirectories: false)
        await #expect(throws: StateStoreError.self) { try await dictionary.accept(item, from: history) }
        #expect(dictionary.state == state)
        #expect(try archive.dictionarySuggestions(in: state) == [item])
    }
}
