import Foundation
import Testing
@testable import OperatorCore

private let t3 = AppRef(id: "com.t3tools.t3code", name: "T3 Code")

/// Numbered ids, like the TS test's `uuid`.
private final class Counter: @unchecked Sendable {
    var n = 0
    func next() -> String { n += 1; return "00000000-0000-4000-8000-" + String(format: "%012d", n) }
}

private func scoped(_ text: String, _ apps: DictionaryApps, _ scope: AppRef?, _ values: [String]) throws -> DictionaryWords.Change {
    try DictionaryWords.addTerms(text, apps, scope: scope, values).get()
}

@Suite("generic dictionary sync")
struct DictionarySyncTests {
    typealias Sync = DictionarySync

    @Test("generic words are pushed and app words stay local")
    func pushed() throws {
        let ids = Counter()
        let local = try scoped("Orbit", .none, t3, ["Forksmith"])
        let state = Sync.track(local.text, local.apps, .empty, uuid: ids.next)
        #expect(Sync.pendingPutWords(local.text, state).map(\.word) == ["Orbit"])
        #expect(state.ids["forksmith"] == nil)
        let removed = Sync.track("", local.apps, state, uuid: ids.next)
        #expect(removed.pendingDeletes == [state.ids["orbit"]!])
        #expect(removed.ids["orbit"] == nil)
    }

    @Test("a word that gains an app leaves the shared list")
    func gainsApp() {
        let ids = Counter()
        let first = Sync.track("Orbit", .none, .empty, uuid: ids.next)
        let scopedWord = DictionaryWords.setWordApps("Orbit", .none, "Orbit", [t3])
        let next = Sync.track(scopedWord.text, scopedWord.apps, first, uuid: ids.next)
        #expect(next.pendingDeletes == [first.ids["orbit"]!])
        #expect(Sync.pendingPutWords(scopedWord.text, next).isEmpty)
    }

    @Test("a server generic word arrives, an app word does not, and a delete does")
    func serverWords() throws {
        let ids = Counter()
        let withApp = try scoped("", .none, t3, ["Forksmith"])
        let local = try DictionaryWords.addTerms(withApp.text, withApp.apps, scope: nil, ["Orbit"]).get()
        var state = Sync.track(local.text, local.apps, .empty, uuid: ids.next)
        let page = [
            Sync.RemoteWord(id: "server-orbit", word: "Orbit", apps: []),
            Sync.RemoteWord(id: "server-qwen", word: "Qwen", apps: []),
            Sync.RemoteWord(id: "server-mail", word: "MailWord", apps: [t3]),
        ]
        var applied = Sync.applyRemote(local.text, local.apps, state, words: page, now: 10)
        #expect(applied.text.split(separator: "\n").map(String.init).sorted() == ["Forksmith", "Orbit", "Qwen"])
        #expect(applied.state.ids["orbit"] == "server-orbit")
        #expect(applied.state.ids["qwen"] == "server-qwen")
        #expect(applied.state.pendingPuts == [])
        #expect(!applied.text.contains("MailWord"))
        state = applied.state
        state.since = 10
        applied = Sync.applyRemote(applied.text, applied.apps, state, words: [.init(id: "server-qwen", word: "", deletedAt: 11)], now: 12)
        #expect(applied.text.split(separator: "\n").map(String.init).sorted() == ["Forksmith", "Orbit"])
        #expect(applied.state.ids["qwen"] == nil)
    }

    @Test("a delete on the server does not remove an app word of the same spelling")
    func deleteKeepsAppWord() throws {
        let local = try scoped("", .none, t3, ["Orbit"])
        let applied = Sync.applyRemote(local.text, local.apps, .init(since: 1), words: [.init(id: "server-orbit", word: "", apps: [], deletedAt: 2)], now: 3)
        #expect(applied.text == "Orbit")
    }

    @Test("the first pull keeps a generic word that has not reached the server yet")
    func firstPull() {
        let ids = Counter()
        let state = Sync.track("LocalOnly", .none, .empty, uuid: ids.next)
        let applied = Sync.applyRemote("LocalOnly", .none, state, words: [], now: 4)
        #expect(applied.text == "LocalOnly")
        #expect(Sync.notePut(state, id: state.pendingPuts[0]).pendingPuts == [])
        #expect(Sync.noteDeleted(state, id: "missing").pendingDeletes == [])
    }

    @Test("stored sync state ignores junk")
    func junk() {
        #expect(Sync.State(stored: nil) == .empty)
        let stored = StoredJSON.parse(#"{"since":3,"ids":{"Orbit":"abc","bad":1},"pendingPuts":["abc",2],"pendingDeletes":[]}"#)
        #expect(Sync.State(stored: stored).ids == ["orbit": "abc"])
        #expect(Sync.State(stored: stored).pendingPuts == ["abc"])
        #expect(Sync.State(stored: stored).since == 3)
    }

    @Test("a server word decodes with deleted_at")
    func remoteWordJSON() throws {
        let word = try JSONDecoder().decode(Sync.RemoteWord.self, from: Data(#"{"id":"a","word":"Orbit","apps":[],"deleted_at":5}"#.utf8))
        #expect(word == .init(id: "a", word: "Orbit", apps: [], deletedAt: 5))
    }
}
