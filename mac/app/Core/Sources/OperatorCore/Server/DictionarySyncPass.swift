import Foundation

/// Where a Dictionary sync reads and writes: the Dictionary model in the app, a fake in tests.
@MainActor
public protocol DictionarySyncStore: AnyObject {
    var syncWords: String { get }
    var syncApps: DictionaryApps { get }
    var syncState: DictionarySync.State { get }
    func saveSyncState(_ state: DictionarySync.State)
    /// The server's words folded in, with the new state.
    func applySynced(words: String, apps: DictionaryApps, state: DictionarySync.State)
}

/// One Dictionary sync with the Operator server (port of App.tsx `runDictionarySync`): new and removed
/// generic words are tracked, deletes and puts go out (the state is saved after each, so a failure
/// resumes there), then the changes since the last pull come in. When the Dictionary changed while
/// the pull ran, nothing is applied and the caller runs again.
public enum DictionarySyncPass {
    public enum Outcome: Sendable, Equatable {
        case synced
        /// The Dictionary changed meanwhile: run again.
        case again
    }

    public typealias Call = @MainActor (DictionaryCall) async throws(ServerAccountError) -> ServerResponse

    @MainActor
    public static func run(_ store: DictionarySyncStore, call: Call) async throws(ServerAccountError) -> Outcome {
        let words = store.syncWords
        let apps = store.syncApps
        var state = DictionarySync.track(words, apps, store.syncState)
        store.saveSyncState(state)
        for id in state.pendingDeletes {
            let answer = try await call(.delete(id: id))
            guard answer.status == 200 || answer.status == 404 else { throw failure(answer) }
            state = DictionarySync.noteDeleted(state, id: id)
            store.saveSyncState(state)
        }
        for item in DictionarySync.pendingPutWords(words, state) {
            let answer = try await call(.put(id: item.id, word: item.word))
            if answer.status == 200 { state = DictionarySync.notePut(state, id: item.id) }
            else if answer.status != 409 { throw failure(answer) }
            store.saveSyncState(state)
        }
        let page = try await call(.list(since: state.since))
        guard page.status == 200, let list = page.body?["words"]?.array, let now = page.body?["now"]?.double else { throw failure(page) }
        if store.syncWords != words || store.syncApps != apps { return .again }
        let applied = DictionarySync.applyRemote(words, apps, state, words: list.compactMap(remoteWord), now: now)
        store.applySynced(words: applied.text, apps: applied.apps, state: applied.state)
        return .synced
    }

    private static func failure(_ answer: ServerResponse) -> ServerAccountError {
        ServerAccountError(answer.body?["error"]?["message"]?.string ?? "The dictionary could not sync.")
    }

    /// A server word: `{id, word, apps?: [{id, name}], deleted_at?}`.
    static func remoteWord(_ json: HelperJSON) -> DictionarySync.RemoteWord? {
        guard let id = json["id"]?.string, let word = json["word"]?.string else { return nil }
        let apps = json["apps"]?.array?.compactMap { app -> AppRef? in
            guard let id = app["id"]?.string else { return nil }
            return AppRef(id: id, name: app["name"]?.string ?? id)
        }
        return DictionarySync.RemoteWord(id: id, word: word, apps: apps, deletedAt: json["deleted_at"]?.double)
    }
}

extension DictionaryModel: DictionarySyncStore {
    public var syncWords: String { state.words }
    public var syncApps: DictionaryApps { state.apps }
    public var syncState: DictionarySync.State { state.sync }

    public func saveSyncState(_ sync: DictionarySync.State) {
        guard sync != state.sync else { return }
        var next = state
        next.sync = sync
        update(next)
    }

    public func applySynced(words: String, apps: DictionaryApps, state sync: DictionarySync.State) {
        var next = state
        next.words = words
        next.apps = apps
        next.sync = sync
        guard next != state else { return }
        update(next)
    }
}
