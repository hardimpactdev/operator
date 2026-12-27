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
        // As the review page does: a second save starts from the saved correction.
        var draft = TranscriptReviewDraft(original: detail.run.extra["recognition"]?.string,
                                          saved: detail.corrections.last { $0.stage == .recognition })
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
    }

    /// The same review saved for two recordings.
    private func reviewed(_ original: String, _ corrected: String) -> [DictionarySuggestion.Evidence] {
        ["a", "b"].map { .init(run: $0, app: editor, original: original, corrected: corrected) }
    }

    @Test(arguments: [("Use Kubernetes", "Use Qwen", "Qwen"), ("Use Kubernetes dev server", "Use Qwen dev server", "Qwen"),
                      ("They operated it", "They operator it", "Operator"), ("Operated by hand", "Operator by hand", "Operator"),
                      ("They send it", "They sent it", "sent"),
                      ("Run Import form GitHub", "Run Import from GitHub", "Import from GitHub"),
                      ("Imports from GitHub", "Import from GitHub", "Import from GitHub")])
    func reviewsNeedARelatedUncommonWordToo(_ original: String, _ corrected: String, _ word: String) {
        #expect(DictionarySuggestion.proposals(reviewed(original, corrected), in: DictionaryState(words: word)).isEmpty)
    }

    @Test func reviewsKeepNamesAndPhrases() {
        #expect(DictionarySuggestion.proposals(reviewed("Ask cloud now", "Ask Claude now"), in: DictionaryState(words: "Claude"))
            .map(\.heard) == ["cloud"])
        #expect(DictionarySuggestion.proposals(reviewed("Run feed dev server", "Run Vite dev server"), in: DictionaryState(words: "Vite dev server"))
            .map(\.heard) == ["feed dev server"])
        #expect(DictionarySuggestion.proposals(reviewed("Run Import from Gidhub", "Run Import from GitHub"), in: DictionaryState(words: "Import from GitHub"))
            .map(\.heard) == ["import from gidhub"])
        #expect(DictionarySuggestion.proposals(reviewed("Ask cloud code now", "Ask Claude code now"), in: DictionaryState(words: "Claude code"))
            .map(\.heard) == ["cloud code"])
    }

    @Test func nameOfCommonWordsCountsAtTheStartOfASentence() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = "Newark office"
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: ["a", "b", "c"].map { run($0, text) })
        let archive = try #require(history.archive)
        let state = DictionaryState(words: "New York")
        try await review(history, "a", "New York office")
        #expect(try archive.dictionarySuggestions(in: state).isEmpty)
        try await review(history, "b", "New York office")
        var item = try #require(try archive.dictionarySuggestions(in: state).first)
        #expect(item.term == "New York" && item.heard == "newark" && item.count == 2 && item.acceptTitle == "Add spelling")
        try await observe(history, "c", "Newark", "New York")
        item = try #require(try archive.dictionarySuggestions(in: state).first)
        #expect(item.count == 3)
        // Not typed as the stored name, or only capitalized by its place in the sentence.
        #expect(DictionarySuggestion.proposals(reviewed("Newark office", "New york office"), in: state).isEmpty)
        #expect(DictionarySuggestion.proposals(reviewed("Newark office", "New york office"), in: DictionaryState(words: "New york")).isEmpty)
    }

    @Test func reviewOfOnlyANamesCaseCounts() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = "use openai today"
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: ["a", "b", "c", "d"].map { run($0, text) })
        let archive = try #require(history.archive)
        // Approving unchanged text, or a capital at the start of the sentence, is no evidence.
        for id in ["c", "d"] {
            try await review(history, id, "Use openai today")
            var draft = TranscriptReviewDraft(original: text)
            draft.text = text
            #expect(!DictionarySuggestion.editedSpelling(draft))
        }
        #expect(try archive.dictionarySuggestions(in: DictionaryState()).isEmpty)
        try await review(history, "a", "Use OpenAI today")
        #expect(try archive.dictionarySuggestions(in: DictionaryState()).isEmpty)
        try await observe(history, "a", "openai", "OpenAI")
        #expect(try archive.dictionarySuggestions(in: DictionaryState()).isEmpty)
        try await observe(history, "b", "openai", "OpenAI")
        var item = try #require(try archive.dictionarySuggestions(in: DictionaryState()).first)
        #expect(item.isNewWord && item.term == "OpenAI" && item.heard == "openai" && item.count == 2)
        try await review(history, "c", "Use OpenAI today")
        item = try #require(try archive.dictionarySuggestions(in: DictionaryState()).first)
        #expect(item.count == 3)
        // Two reviews are enough by themselves.
        #expect(DictionarySuggestion.proposals(reviewed("use openai with github", "Use OpenAI with GitHub."), in: DictionaryState())
            .map(\.term) == ["GitHub", "OpenAI"])
    }

    @Test func secondSaveKeepsWhatTheFirstConfirmed() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let texts = ["a": "use openai with github", "b": "use openai with github", "c": "ask quen today", "d": "ask quen today"]
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: texts.keys.sorted().map { run($0, texts[$0]!) })
        let archive = try #require(history.archive)
        for id in ["a", "b"] {
            try await review(history, id, "Use OpenAI with github")
            try await review(history, id, "Use OpenAI with GitHub")
        }
        for id in ["c", "d"] {
            try await review(history, id, "ask Qwen today")
            try await review(history, id, "Ask Qwen today, please")
            try await review(history, id, "Ask Qwen today.")
        }
        #expect(try archive.dictionarySuggestions(in: DictionaryState()).map(\.term) == ["GitHub", "OpenAI", "Qwen"])
        // A withdrawn review confirms nothing until its words are edited again.
        try await history.markFault("a", source: .neither)
        try await review(history, "a", "Use OpenAI with GitHub!")
        #expect(try archive.dictionarySuggestions(in: DictionaryState()).map(\.term) == ["Qwen"])
    }

    @Test func inheritedCaseIsNotConfirmedByAnotherEdit() {
        let saved = TranscriptArchive.Correction(id: "1", stage: .recognition, target: "Use OpenAI today", approvedUnchanged: false, created: "")
        var draft = TranscriptReviewDraft(original: "Use openai today", saved: saved)
        #expect(!DictionarySuggestion.editedSpelling(draft))
        draft.text = "Use OpenAI Today"
        #expect(!DictionarySuggestion.editedSpelling(draft))
        draft.text = "Use OpenAi today"
        #expect(DictionarySuggestion.editedSpelling(draft))
    }

    @Test func phraseReplacesOnlyItsOwnWordsVariant() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = "Run Vitee dev server with Quen"
        let history = TranscriptHistory(store: StateStore(folder: folder), runs: [run("a", text), run("b", text)])
        for id in ["a", "b"] {
            try await review(history, id, "Run Vitee dev server with Qwen")
            try await observe(history, id, "Vitee dev server", "Vite dev server")
        }
        let items = try #require(try history.archive?.dictionarySuggestions(in: DictionaryState(words: "Vite\nQwen")))
        #expect(items.map(\.term) == ["Qwen", "Vite dev server"])
        #expect(items.map(\.heard) == ["quen", "vitee dev server"] && items.map(\.count) == [2, 2])
        #expect(items.map(\.acceptTitle) == ["Add spelling", "Add phrase"])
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
