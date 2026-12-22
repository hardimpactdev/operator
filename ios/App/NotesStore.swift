import Foundation
import Observation

struct Note: Codable, Identifiable, Equatable {
    var id: UUID
    var text: String
    var createdAt: Double
    var updatedAt: Double?
    var deletedAt: Double?
    var language: String?
    var audioSeconds: Double?

    enum CodingKeys: String, CodingKey {
        case id, text, language
        case createdAt = "created_at", updatedAt = "updated_at", deletedAt = "deleted_at", audioSeconds = "audio_seconds"
    }

    var created: Date { Date(timeIntervalSince1970: createdAt) }
}

/// Notes are saved on the phone and synced with the Operator server. The list works offline. Changes made here wait in `pendingPuts`/`pendingDeletes` until a sync sends
/// them; a sync then fetches everything changed on the server since the last one.
@MainActor @Observable
final class NotesStore {
    private struct Saved: Codable {
        var notes: [Note] = []
        var pendingPuts: Set<UUID> = []
        var pendingDeletes: Set<UUID> = []
        var since: Double?
    }

    private(set) var notes: [Note] = []
    private(set) var syncing = false
    private(set) var syncError: String?
    private(set) var requiresSignIn = false
    private var saved = Saved()
    private var syncAgain = false
    private var connectionGeneration = 0

    private var liveDraft: UUID?
    private var checkpoint: Task<Void, Never>?
    private var lastCheckpoint = Date.distantPast

    private let file: URL

    init(file: URL? = nil) {
        self.file = file ?? Shared.dataFolder
            .appendingPathComponent("notes.json")
        if let data = try? Data(contentsOf: self.file), let loaded = try? JSONDecoder().decode(Saved.self, from: data) {
            saved = loaded
        }
        publish()
    }

    var pendingCount: Int { saved.pendingPuts.count + saved.pendingDeletes.count }

    func isPending(_ id: UUID) -> Bool { saved.pendingPuts.contains(id) }

    @discardableResult
    func add(_ text: String, language: String? = nil, audioSeconds: Double? = nil, live: Bool = false) -> Note {
        let note = Note(id: UUID(), text: text, createdAt: Date().timeIntervalSince1970, language: language, audioSeconds: audioSeconds)
        if live {
            liveDraft = note.id
            lastCheckpoint = .distantPast
        }
        saved.notes.append(note)
        saved.pendingPuts.insert(note.id)
        commit(live: live)
        return note
    }

    func update(_ id: UUID, text: String, language: String? = nil, audioSeconds: Double? = nil, live: Bool = false) {
        guard let index = saved.notes.firstIndex(where: { $0.id == id }) else { return }
        var note = saved.notes[index]
        if note.text == text, language == nil || note.language == language, audioSeconds == nil || note.audioSeconds == audioSeconds { return }
        note.text = text
        if let language { note.language = language }
        if let audioSeconds { note.audioSeconds = audioSeconds }
        if live { liveDraft = id }
        saved.notes[index] = note
        saved.pendingPuts.insert(id)
        commit(live: live)
    }

    func delete(_ id: UUID) {
        saved.notes.removeAll { $0.id == id }
        saved.pendingPuts.remove(id)
        saved.pendingDeletes.insert(id)
        commit()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(saved) { try? data.write(to: file, options: .atomic) }
    }

    func checkpointDraft() {
        checkpoint?.cancel()
        checkpoint = nil
        guard liveDraft != nil else { return }
        persist()
        lastCheckpoint = Date()
    }

    func finishDraft() {
        guard liveDraft != nil else { return }
        checkpointDraft()
        liveDraft = nil
        Task { await sync() }
    }

    private func commit(live: Bool = false) {
        publish()
        guard live else {
            persist()
            Task { await sync() }
            return
        }
        // Checkpoint the first edit now and later phrases at most one second apart.
        if Date().timeIntervalSince(lastCheckpoint) >= 1 {
            checkpointDraft()
        } else if checkpoint == nil {
            checkpoint = Task {
                do { try await Task.sleep(for: .seconds(1 - Date().timeIntervalSince(lastCheckpoint))) }
                catch { return }
                checkpointDraft()
            }
        }
    }

    private func publish() {
        notes = saved.notes.filter { $0.deletedAt == nil }.sorted { $0.createdAt > $1.createdAt }
    }

    func sync() async {
        if syncing { syncAgain = true; return }
        syncing = true
        defer { syncing = false }
        repeat {
            syncAgain = false
            guard let server = OperatorServer.current else { return }
            await syncPass(server, generation: connectionGeneration)
        } while syncAgain
    }

    private func syncPass(_ server: OperatorServer, generation: Int) async {
        do {
            for id in saved.pendingDeletes {
                try await server.delete(id)
                guard generation == connectionGeneration else { return }
                saved.pendingDeletes.remove(id)
            }
            for id in saved.pendingPuts where id != liveDraft {
                guard let note = saved.notes.first(where: { $0.id == id }) else { saved.pendingPuts.remove(id); continue }
                let stored = try await server.put(note)
                guard generation == connectionGeneration else { return }
                // An edit made while this request ran stays pending.
                if let index = saved.notes.firstIndex(where: { $0.id == id }), saved.notes[index] == note {
                    saved.notes[index] = stored
                    saved.pendingPuts.remove(id)
                }
            }
            let page = try await server.notes(since: saved.since)
            guard generation == connectionGeneration else { return }
            // A full fetch merges into the phone's notes. Reconnecting or choosing a different
            // server must not erase local copies. Explicit server tombstones still apply below.
            for note in page.notes where !saved.pendingPuts.contains(note.id) && !saved.pendingDeletes.contains(note.id) {
                saved.notes.removeAll { $0.id == note.id }
                if note.deletedAt == nil { saved.notes.append(note) }
            }
            saved.since = page.now
            syncError = nil
            requiresSignIn = false
        } catch {
            guard generation == connectionGeneration else { return }
            requiresSignIn = (error as? OperatorServer.Failure)?.requiresSignIn == true
            syncError = error.localizedDescription
        }
        publish()
        persist()
    }

    /// After the server address or token changes: fetch everything again.
    func resetSync() {
        connectionGeneration += 1
        syncError = nil
        requiresSignIn = false
        saved.since = nil
        Task { await sync() }
    }
}

/// The note editor's text. It follows the stored note while it is unedited (the whole-recording
/// text that replaces a note saved from the tail arrives after the editor opened), and only a
/// changed draft is saved when the editor closes, so an unedited draft never writes stale text
/// over that correction, and an edit is never replaced under the user. While the note is being
/// recorded or transcribed (`live`), its live text owns it: the editor is read only, so no edit
/// can start that the dictation would then overwrite.
struct NoteDraft: Equatable {
    private(set) var text = ""
    /// The stored text the draft last took.
    private(set) var base = ""
    var edited: Bool { text != base }

    init(_ stored: String = "") {
        text = stored
        base = stored
    }

    /// The user typed. Refused while the live text owns the note.
    mutating func type(_ new: String, live: Bool) {
        guard !live else { return }
        text = new
    }

    /// The stored text changed: taken while the draft is unedited.
    mutating func stored(_ new: String) {
        guard !edited else { return }
        self = NoteDraft(new)
    }

    /// The text to save when the editor closes, or nil when there is nothing to save.
    func save() -> String? {
        edited ? text : nil
    }
}
