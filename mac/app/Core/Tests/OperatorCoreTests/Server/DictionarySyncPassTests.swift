import Foundation
import Testing
@testable import OperatorCore

/// App.tsx `runDictionarySync` over the pure `DictionarySync` rules.
@MainActor
@Suite("Dictionary sync with the Operator server")
struct DictionarySyncPassTests {
    final class Store: DictionarySyncStore {
        var syncWords: String
        var syncApps: DictionaryApps
        var syncState: DictionarySync.State
        var saves = 0
        init(_ words: String, apps: DictionaryApps = .none, state: DictionarySync.State = .empty) {
            syncWords = words; syncApps = apps; syncState = state
        }
        func saveSyncState(_ state: DictionarySync.State) { syncState = state; saves += 1 }
        func applySynced(words: String, apps: DictionaryApps, state: DictionarySync.State) {
            syncWords = words; syncApps = apps; syncState = state
        }
    }

    let a = "0b6f7c3e-8d1a-4c2b-9e4f-1a2b3c4d5e6f"
    let b = "1b6f7c3e-8d1a-4c2b-9e4f-1a2b3c4d5e6f"

    @Test func new_generic_words_go_out_and_server_words_come_in() async throws {
        let store = Store("Operator\nSanne", apps: DictionaryApps(names: ["com.apple.mail": "Mail"], words: ["sanne": ["com.apple.mail"]]))
        var calls: [DictionaryCall] = []
        var putID = ""
        let outcome = try await DictionarySyncPass.run(store) { call throws(ServerAccountError) in
            calls.append(call)
            if case .put(let id, _) = call { putID = id }
            // The first pull is the full list: it has the word just put, and the phone's.
            if case .list = call {
                return response(200, ["words": [["id": .string(putID), "word": "Operator"], ["id": .string(self.b), "word": "WireGuard"]], "now": 1000])
            }
            return response(200, ["ok": true])
        }
        #expect(outcome == .synced)
        // Only the generic word is put; the app-tagged one stays on this Mac.
        guard case .put(let id, "Operator") = calls[0] else { Issue.record("expected a put, got \(calls)"); return }
        #expect(calls.count == 2 && calls[1] == .list(since: nil))
        #expect(DictionaryWords.terms(store.syncWords) == ["Operator", "Sanne", "WireGuard"])
        #expect(store.syncState.since == 1000)
        #expect(store.syncState.pendingPuts.isEmpty)
        #expect(store.syncState.ids == ["operator": id, "wireguard": b])
    }

    @Test func removed_words_are_deleted_and_a_missing_one_is_fine() async throws {
        let store = Store("Operator", state: DictionarySync.State(since: 10, ids: ["operator": a, "orbit": b]))
        var calls: [DictionaryCall] = []
        _ = try await DictionarySyncPass.run(store) { call throws(ServerAccountError) in
            calls.append(call)
            if case .delete = call { return response(404, nil) }
            return response(200, ["words": [], "now": 20])
        }
        #expect(calls == [.delete(id: b), .list(since: 10)])
        #expect(store.syncState.pendingDeletes.isEmpty)
        #expect(store.syncState.ids == ["operator": a])
        #expect(store.syncState.since == 20)
    }

    @Test func a_word_the_server_has_already_is_not_an_error() async throws {
        let store = Store("Operator")
        let outcome = try await DictionarySyncPass.run(store) { call throws(ServerAccountError) in
            if case .put = call { return response(409, ["error": ["message": "exists"]]) }
            return response(200, ["words": [], "now": 1])
        }
        #expect(outcome == .synced)
        // A 409 put stays pending: the server's own id comes with the next full list.
        #expect(store.syncState.pendingPuts.count == 1)
    }

    @Test func a_failure_says_why_and_keeps_what_went_out() async {
        let store = Store("Operator\nOrbit")
        var puts = 0
        await #expect(throws: ServerAccountError("Word limit reached.")) {
            try await DictionarySyncPass.run(store) { call throws(ServerAccountError) in
                guard case .put = call else { return response(200, ["words": [], "now": 1]) }
                puts += 1
                return puts == 1 ? response(200, nil) : response(422, ["error": ["message": "Word limit reached."]])
            }
        }
        // The first put is recorded, so the next pass sends only the second.
        #expect(store.syncState.pendingPuts.count == 1)
        #expect(store.syncState.since == nil)
        await #expect(throws: ServerAccountError("The dictionary could not sync.")) {
            try await DictionarySyncPass.run(Store("")) { _ throws(ServerAccountError) in response(500, nil) }
        }
        await #expect(throws: ServerAccountError("Cannot reach the Operator server.")) {
            try await DictionarySyncPass.run(Store("")) { _ throws(ServerAccountError) in throw ServerAccountError("Cannot reach the Operator server.") }
        }
    }

    @Test func a_change_during_the_pull_runs_again_without_applying() async throws {
        let store = Store("Operator", state: DictionarySync.State(since: 5, ids: ["operator": a]))
        let outcome = try await DictionarySyncPass.run(store) { call throws(ServerAccountError) in
            store.syncWords = "Operator\nOrbit"
            return response(200, ["words": [["id": .string(self.b), "word": "WireGuard"]], "now": 9])
        }
        #expect(outcome == .again)
        #expect(store.syncWords == "Operator\nOrbit")
        #expect(store.syncState.since == 5)
    }

    @Test func server_words_with_apps_or_deleted_are_read() {
        #expect(DictionarySyncPass.remoteWord(["id": "x", "word": "Sanne", "apps": [["id": "com.apple.mail", "name": "Mail"]], "deleted_at": 7])
                == DictionarySync.RemoteWord(id: "x", word: "Sanne", apps: [AppRef(id: "com.apple.mail", name: "Mail")], deletedAt: 7))
        #expect(DictionarySyncPass.remoteWord(["word": "no id"]) == nil)
    }

    @Test func the_dictionary_model_saves_what_sync_brings() {
        let model = DictionaryModel(store: nil, state: DictionaryState(words: "Operator"))
        model.saveSyncState(DictionarySync.State(since: 3))
        #expect(model.state.sync.since == 3)
        model.applySynced(words: "Operator\nOrbit", apps: .none, state: DictionarySync.State(since: 4))
        #expect(model.terms == ["Operator", "Orbit"] && model.state.sync.since == 4)
    }
}
