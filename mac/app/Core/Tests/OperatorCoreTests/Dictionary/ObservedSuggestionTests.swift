import Foundation
import Testing
@testable import OperatorCore

/// Suggestions from edits made to pasted text, alone and together with saved reviews.
@MainActor
struct ObservedSuggestionTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let editor = AppRef(id: "test.editor", name: "Editor")
    private let mail = AppRef(id: "test.mail", name: "Mail")

    private func run(_ id: String, _ text: String = "Ask Quen now", in app: AppRef? = nil) -> Run {
        let app = app ?? editor
        var item = Run(id: id, text: text, mode: .dictation, appId: app.id, appName: app.name)
        item.extra["recognition"] = .string(text)
        return item
    }

    private func review(_ history: TranscriptHistory, _ id: String, _ text: String) async throws {
        let detail = try #require(try history.archive?.detail(id))
        try await history.markFault(id, source: .recognition)
        var draft = TranscriptReviewDraft(original: detail.run.extra["recognition"]?.string)
        draft.text = text
        try await history.saveCorrection(id, stage: .recognition, draft: draft, unchanged: false)
    }

    private func observe(_ history: TranscriptHistory, _ id: String, _ from: String = "Quen", _ to: String = "Qwen",
                         in app: AppRef? = nil) async throws {
        #expect(try await history.recordObservedEdit(runId: id, pasted: from, edited: to, app: app))
    }

    /// Two recordings with the same edit, both in the middle of a sentence.
    private func twice(_ heard: String, _ edited: String, pasted: String? = nil, opening: Bool = false) -> [DictionarySuggestion.Evidence] {
        let pasted = pasted ?? heard
        return ["a", "b"].map {
            .init(run: $0, app: editor, original: heard, corrected: edited,
                  observed: .init(pasted: pasted, delivered: opening ? "Done. \(pasted) works" : "Please use \(pasted) today"))
        }
    }

    @Test func newWordNeedsTwoRecordings() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: [run("a"), run("b")])
        let archive = try #require(history.archive)
        let revision = history.suggestionRevision
        try await observe(history, "a")
        try await observe(history, "a")
        #expect(history.suggestionRevision == revision + 2)
        #expect(try archive.dictionarySuggestions(in: DictionaryState()).isEmpty)
        // A review of the same recording is not a second recording.
        try await review(history, "a", "Ask Qwen now")
        #expect(try archive.dictionarySuggestions(in: DictionaryState()).isEmpty)
        try await observe(history, "b")
        let items = try archive.dictionarySuggestions(in: DictionaryState())
        let item = try #require(items.first)
        #expect(items.count == 1 && item.count == 2 && item.isNewWord && item.acceptTitle == "Add word")
        #expect(item.term == "Qwen" && item.heard == "quen")
        #expect(item.apps == [editor.id] && item.newWordIn == editor && item.newPhraseIn == nil)
        #expect(try await !history.recordObservedEdit(runId: "missing", pasted: "Quen", edited: "Qwen", app: nil))
        #expect(history.suggestionRevision == revision + 5)
        try await history.delete("a")
        #expect(try archive.dictionarySuggestions(in: DictionaryState()).isEmpty)
    }

    @Test func existingWordVariantNeedsTwoRecordings() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: [run("a"), run("b")])
        let archive = try #require(history.archive)
        let state = DictionaryState(words: "Qwen")
        try await review(history, "a", "Ask Qwen now")
        try await observe(history, "a")
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
        try await observe(history, "b")
        let item = try #require(try archive.dictionarySuggestions(in: state).first)
        #expect(item.term == "Qwen" && item.heard == "quen" && item.count == 2)
        #expect(!item.isNewWord && item.acceptTitle == "Add spelling")
        // Marked correct: the edit was the user's own change.
        try await history.markFault("b", source: .neither)
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
    }

    @Test func manualReviewsAloneSuggestANewWord() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: [run("a"), run("b")])
        for id in ["a", "b"] { try await review(history, id, "Ask Qwen now") }
        let item = try #require(try history.archive?.dictionarySuggestions(in: DictionaryState()).first)
        #expect(item.isNewWord && item.term == "Qwen" && item.heard == "quen" && item.count == 2)
    }

    @Test func newWordFromSeveralAppsIsGlobal() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = StateStore(folder: folder)
        let history = TranscriptHistory(store: store, runs: [run("a"), run("b", in: mail)])
        try await observe(history, "a")
        try await observe(history, "b")
        let item = try #require(try history.archive?.dictionarySuggestions(in: DictionaryState()).first)
        #expect(item.isNewWord && item.apps.isEmpty && item.newWordIn == nil)
        let dictionary = DictionaryModel(store: store)
        try await dictionary.accept(item, from: history)
        #expect(dictionary.terms == ["Qwen"] && dictionary.apps(of: "Qwen").isEmpty)
        #expect(store.dictionary() == dictionary.state)
    }

    @Test func laterEditAndReviewReplaceAnEarlierEditOfTheSameWords() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: [run("a"), run("b")])
        let archive = try #require(history.archive)
        try await observe(history, "a", "Quen", "Qwe")
        try await observe(history, "a")
        try await observe(history, "b", "Quen", "Queno")
        #expect(try archive.dictionarySuggestions(in: DictionaryState()).isEmpty)
        try await review(history, "b", "Ask Qwen now")
        #expect(try archive.dictionarySuggestions(in: DictionaryState()).map(\.term) == ["Qwen"])
    }

    @Test func dismissedNewWordStaysHidden() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: [run("a"), run("b"), run("c")])
        for id in ["a", "b"] { try await observe(history, id) }
        let item = try #require(try history.archive?.dictionarySuggestions(in: DictionaryState()).first)
        #expect(item.id == TranscriptArchive.key("qwen\u{0}quen\u{0}test.editor"))
        try await history.dismiss(item)
        try await observe(history, "c")
        #expect(try TranscriptArchive(stateFolder: folder).dictionarySuggestions(in: DictionaryState()).isEmpty)
    }

    @Test(arguments: [("send", "sent"), ("form", "from"), ("deploys", "deployed"), ("meeting", "meetings"),
                      ("we will", "we'll"), ("refactors", "refactor"), ("cloud", "Claude"),
                      ("Kubernetes", "Postgres"), ("open Quen today", "try Qwen tomorrow")])
    func revisionsAndRewritesAreNotNewWords(_ heard: String, _ edited: String) throws {
        try #require(CommonWords.bundled != nil)
        #expect(DictionarySuggestion.proposals(twice(heard, edited), in: DictionaryState()).isEmpty)
    }

    @Test func revisionsAreNotVariantsOfAnExistingWord() {
        #expect(DictionarySuggestion.proposals(twice("send", "sent"), in: DictionaryState(words: "sent")).isEmpty)
        #expect(DictionarySuggestion.proposals(twice("operated", "operator"), in: DictionaryState(words: "Operator")).isEmpty)
        #expect(DictionarySuggestion.proposals(twice("Kubernetes", "Qwen"), in: DictionaryState(words: "Qwen")).isEmpty)
        // A Dictionary name typed as stored is meant, although "Claude" is a common word.
        #expect(DictionarySuggestion.proposals(twice("cloud", "Claude"), in: DictionaryState(words: "Claude")).map(\.heard) == ["cloud"])
        // Reviews: unchanged for names, but not for a common word stored in lowercase.
        let manual = twice("send", "sent").map { DictionarySuggestion.Evidence(run: $0.run, app: $0.app, original: $0.original, corrected: $0.corrected) }
        #expect(DictionarySuggestion.proposals(manual, in: DictionaryState(words: "sent")).isEmpty)
    }

    @Test func caseCountsOnlyForNamesInsideASentence() throws {
        for (pasted, edited) in [("openai", "OpenAI"), ("ios", "iOS"), ("laravel", "Laravel")] {
            let item = try #require(DictionarySuggestion.proposals(twice(pasted, edited), in: DictionaryState()).first)
            #expect(item.term == edited && item.heard == pasted && item.isNewWord)
            #expect(DictionarySuggestion.proposals(twice(pasted, edited, opening: true), in: DictionaryState()).isEmpty)
        }
        for (pasted, edited) in [("important", "IMPORTANT"), ("Laravel", "laravel")] {
            #expect(DictionarySuggestion.proposals(twice(pasted, edited), in: DictionaryState()).isEmpty)
        }
    }

    @Test func conflictsLimitsAndMissingWordListSuppressNewWords() {
        let rows = twice("Quen", "Qwen")
        #expect(DictionarySuggestion.proposals(rows, in: DictionaryState()).count == 1)
        #expect(DictionarySuggestion.proposals(rows, in: DictionaryState(), common: nil).isEmpty)
        #expect(DictionarySuggestion.proposals(rows, in: DictionaryState(enabled: false)).isEmpty)
        #expect(DictionarySuggestion.proposals(rows, in: DictionaryState(words: "Quen")).isEmpty)
        var state = DictionaryState(words: "Gwen")
        state.details["gwen"] = DictionaryDetail(soundsLike: ["quen"])
        #expect(DictionarySuggestion.proposals(rows, in: state).isEmpty)
        let full = (0..<DictionaryWords.storedLimit).map { "word\($0)" }
        #expect(DictionarySuggestion.proposals(rows, in: DictionaryState(words: full.joined(separator: "\n"))).isEmpty)
        #expect(DictionarySuggestion.proposals(rows, in: DictionaryState(words: full.dropLast().joined(separator: "\n"))).count == 1)
        let other = DictionarySuggestion.Evidence(run: "c", app: editor, original: "Quen", corrected: "Quinn",
                                                  observed: .init(pasted: "Quen", delivered: "Please use Quen today"))
        #expect(DictionarySuggestion.proposals(rows + [other], in: DictionaryState()).isEmpty)
        state = DictionaryState(words: "Qwen")
        state.details["qwen"] = DictionaryDetail(soundsLike: (0..<DictionaryDetail.variantLimit).map { "alias\($0)" })
        #expect(DictionarySuggestion.proposals(rows, in: state).isEmpty)
    }

    @Test func acceptAddsTheWordInItsAppWithWhatWasHeard() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = StateStore(folder: folder)
        let history = TranscriptHistory(store: store, runs: [run("a"), run("b")])
        for id in ["a", "b"] { try await observe(history, id) }
        let dictionary = DictionaryModel(store: store, state: DictionaryState(words: "Vite"))
        let item = try #require(try history.archive?.dictionarySuggestions(in: dictionary.state).first)
        try await dictionary.accept(item, from: history)
        #expect(dictionary.terms == ["Vite", "Qwen"] && dictionary.apps(of: "Qwen") == [editor.id])
        #expect(dictionary.appName(editor.id) == "Editor")
        #expect(dictionary.detail(of: "Qwen").soundsLike == ["quen"])
        #expect(store.dictionary() == dictionary.state)
        #expect(try history.archive?.dictionarySuggestions(in: dictionary.state).isEmpty == true)
    }

    @Test func acceptAddsNoVariantWhenOnlyCaseWasWrong() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = StateStore(folder: folder)
        let history = TranscriptHistory(store: store, runs: [run("a", "Ask openai now"), run("b", "Ask openai now")])
        for id in ["a", "b"] { try await observe(history, id, "openai", "OpenAI") }
        let dictionary = DictionaryModel(store: store)
        let item = try #require(try history.archive?.dictionarySuggestions(in: dictionary.state).first)
        try await dictionary.accept(item, from: history)
        #expect(dictionary.terms == ["OpenAI"] && dictionary.state.details.isEmpty)
        #expect(store.dictionary() == dictionary.state)
    }

    @Test func refusedAcceptLeavesTheDictionaryUnchanged() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = StateStore(folder: folder)
        let history = TranscriptHistory(store: store, runs: [run("a"), run("b"), run("c")])
        for id in ["a", "b"] { try await observe(history, id) }
        let state = DictionaryState(words: "Vite")
        let dictionary = DictionaryModel(store: store, state: state)
        let stale = try #require(try history.archive?.dictionarySuggestions(in: state).first)
        try await observe(history, "c")
        await #expect(throws: ArchiveError.self) { try await dictionary.accept(stale, from: history) }
        #expect(dictionary.state == state)

        let item = try #require(try history.archive?.dictionarySuggestions(in: state).first)
        try FileManager.default.createDirectory(at: store.url(.dictionary), withIntermediateDirectories: false)
        await #expect(throws: StateStoreError.self) { try await dictionary.accept(item, from: history) }
        #expect(dictionary.state == state)
        #expect(try history.archive?.dictionarySuggestions(in: state) == [item])
    }
}
