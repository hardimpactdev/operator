// Run on a Mac: swiftc Shared/ProductIdentity.swift App/NotesStore.swift scripts/test-notes-store.swift -o /tmp/operator-notes-test && /tmp/operator-notes-test
import Foundation

enum Shared { static let dataFolder = FileManager.default.temporaryDirectory.appendingPathComponent("operator-notes-test-unused-default") }
@MainActor struct OperatorServer {
    struct Failure: LocalizedError {
        var requiresSignIn = false
        var errorDescription: String? { "Test failure" }
    }
    static var current: OperatorServer?
    static var remote: [Note] = []
    static var reject = false
    struct Page { let notes: [Note]; let now: Double }
    func notes(since: Double?) async throws -> Page {
        if Self.reject { throw Failure(requiresSignIn: true) }
        return Page(notes: Self.remote, now: 100)
    }
    static var onPut: ((Note) async -> Void)?
    func put(_ note: Note) async throws -> Note {
        await Self.onPut?(note)
        return note
    }
    func delete(_ id: UUID) async throws {}
}

@main struct Check {
    @MainActor static func main() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("operator-notes-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let note = Note(id: UUID(), text: "Saved on this iPhone", createdAt: 1)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode([note]))
        try JSONSerialization.data(withJSONObject: ["notes": encoded, "pendingPuts": [], "pendingDeletes": []]).write(to: file)
        let store = NotesStore(file: file)
        await store.sync()
        precondition(store.notes == [note], "No server must retain local notes")
        OperatorServer.current = OperatorServer()
        await store.sync()
        precondition(store.notes == [note], "An empty full server fetch must retain local notes")
        OperatorServer.reject = true
        await store.sync()
        precondition(store.requiresSignIn && store.notes == [note], "Rejected credentials must retain local notes")
        OperatorServer.current = nil
        store.resetSync()
        precondition(!store.requiresSignIn && store.syncError == nil && store.notes == [note])
        let reopened = NotesStore(file: file)
        precondition(reopened.notes == [note], "Notes must survive relaunch after removing the server")
        OperatorServer.current = OperatorServer()
        OperatorServer.reject = false
        var deleted = note
        deleted.deletedAt = 101
        OperatorServer.remote = [deleted]
        await reopened.sync()
        precondition(reopened.notes.isEmpty, "Explicit server deletion must still apply")
        var puts = [Note]()
        OperatorServer.remote = []
        OperatorServer.onPut = { sent in
            puts.append(sent)
            if puts.count == 1 {
                reopened.update(sent.id, text: sent.text, audioSeconds: 4)
                await reopened.sync()
            }
        }
        let live = reopened.add("phrase")
        await reopened.sync()
        precondition(puts.count == 2 && puts.last?.audioSeconds == 4)
        precondition(reopened.notes.first { $0.id == live.id }?.audioSeconds == 4 && reopened.pendingCount == 0)
        puts = []
        OperatorServer.onPut = { puts.append($0) }
        let draft = reopened.add("first phrase", live: true)
        precondition(NotesStore(file: file).notes.contains(draft), "The first live phrase must survive relaunch")
        reopened.update(draft.id, text: "second phrase", live: true)
        await reopened.sync()
        precondition(puts.isEmpty, "A foreground sync must defer an active draft")
        reopened.update(draft.id, text: "third phrase", live: true)
        reopened.checkpointDraft()
        precondition(NotesStore(file: file).notes.first { $0.id == draft.id }?.text == "third phrase")
        reopened.finishDraft()
        await reopened.sync()
        precondition(puts.count == 1 && puts.first?.text == "third phrase" && reopened.pendingCount == 0)
        print("PASS: offline and concurrent note sync, explicit deletes, draft checkpoints and final upload")
    }
}
