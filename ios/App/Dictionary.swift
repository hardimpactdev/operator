import Foundation
import Observation
import SwiftUI

struct DictionaryApp: Codable, Equatable, Hashable, Identifiable {
    var id: String
    var name: String
}

struct DictionaryWord: Codable, Identifiable, Equatable {
    var id: UUID
    var word: String
    var apps: [DictionaryApp]
    var updatedAt: Double?
    var deletedAt: Double?

    enum CodingKeys: String, CodingKey {
        case id, word, apps
        case updatedAt = "updated_at"
        case deletedAt = "deleted_at"
    }
}

/// Dictionary words live on the Operator server and in the App Group, same sync as notes.
/// A word with no apps is used in every app.
@MainActor @Observable
final class DictionaryStore {
    static let storedLimit = 300

    private struct Saved: Codable {
        var words: [DictionaryWord] = []
        var pendingPuts: Set<UUID> = []
        var pendingDeletes: Set<UUID> = []
        var since: Double?
    }

    private(set) var words: [DictionaryWord] = []
    private(set) var syncing = false
    private(set) var syncError: String?
    private var saved = Saved()
    private var syncAgain = false
    private var connectionGeneration = 0

    private let file = Shared.dataFolder
        .appendingPathComponent("dictionary.json")

    init() {
        if let data = try? Data(contentsOf: file), let loaded = try? JSONDecoder().decode(Saved.self, from: data) {
            saved = loaded
        }
        publish()
    }

    var pendingCount: Int { saved.pendingPuts.count + saved.pendingDeletes.count }

    /// Trimmed, one line of spaces, at most 80 characters. Empty when there is nothing to keep.
    static func clean(_ text: String) -> String {
        String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
    }

    func add(_ text: String) -> String? {
        let word = Self.clean(text)
        guard !word.isEmpty else { return nil }
        if words.contains(where: { $0.word.caseInsensitiveCompare(word) == .orderedSame }) {
            return "“\(word)” is already in the dictionary."
        }
        guard words.count < Self.storedLimit else { return "The dictionary holds up to \(Self.storedLimit) words." }
        let made = DictionaryWord(id: UUID(), word: word, apps: [], updatedAt: nil, deletedAt: nil)
        saved.words.append(made)
        saved.pendingPuts.insert(made.id)
        commit()
        return nil
    }

    /// Change a word's spelling. Apps already stored on it stay as they are.
    func update(_ id: UUID, text: String, apps: [DictionaryApp]) -> String? {
        let word = Self.clean(text)
        guard !word.isEmpty else { return "Enter a word." }
        if words.contains(where: { $0.id != id && $0.word.caseInsensitiveCompare(word) == .orderedSame }) {
            return "“\(word)” is already in the dictionary."
        }
        guard let index = saved.words.firstIndex(where: { $0.id == id }) else { return nil }
        let next = apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        guard saved.words[index].word != word || saved.words[index].apps != next else { return nil }
        saved.words[index].word = word
        saved.words[index].apps = next
        saved.pendingPuts.insert(id)
        commit()
        return nil
    }

    func delete(_ id: UUID) {
        saved.words.removeAll { $0.id == id }
        saved.pendingPuts.remove(id)
        saved.pendingDeletes.insert(id)
        commit()
    }

    private func commit() {
        publish()
        if let data = try? JSONEncoder().encode(saved) { try? data.write(to: file, options: .atomic) }
        Task { await sync() }
    }

    private func publish() {
        words = saved.words.filter { $0.deletedAt == nil }.sorted { $0.word.localizedCaseInsensitiveCompare($1.word) == .orderedAscending }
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
                try await server.deleteWord(id)
                guard generation == connectionGeneration else { return }
                saved.pendingDeletes.remove(id)
            }
            for id in saved.pendingPuts {
                guard let word = saved.words.first(where: { $0.id == id }) else { saved.pendingPuts.remove(id); continue }
                let stored = try await server.put(word)
                guard generation == connectionGeneration else { return }
                if let index = saved.words.firstIndex(where: { $0.id == id }),
                   saved.words[index].word == word.word, saved.words[index].apps == word.apps {
                    saved.words[index] = stored
                    saved.pendingPuts.remove(id)
                }
            }
            let page = try await server.dictionary(since: saved.since)
            guard generation == connectionGeneration else { return }
            if saved.since == nil {
                let pending = saved.pendingPuts
                saved.words.removeAll { !pending.contains($0.id) }
            }
            for word in page.words where !saved.pendingPuts.contains(word.id) && !saved.pendingDeletes.contains(word.id) {
                // A word tagged to Mac apps is not a phone word. Drop a local copy, and leave it on the server.
                if !word.apps.isEmpty {
                    saved.words.removeAll { $0.id == word.id }
                    continue
                }
                saved.words.removeAll { $0.id == word.id }
                if word.deletedAt == nil { saved.words.append(word) }
            }
            saved.since = page.now
            syncError = nil
        } catch {
            guard generation == connectionGeneration else { return }
            let text = error.localizedDescription
            syncError = text.contains("404") ? "This server does not have a dictionary yet." : text
        }
        publish()
        if let data = try? JSONEncoder().encode(saved) { try? data.write(to: file, options: .atomic) }
    }

    func resetSync() {
        connectionGeneration += 1
        saved.since = nil
        Task { await sync() }
    }
}

struct DictionaryView: View {
    @Environment(DictionaryStore.self) private var dictionary
    @State private var draft = ""
    @State private var note: String?
    @State private var editing: UUID?
    @State private var editText = ""
    @FocusState private var editFocused: Bool
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        List {
            Section {
                TextField("Add a word", text: $draft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { add() }
            } footer: {
                Text(footer)
            }
            Section {
                ForEach(dictionary.words) { word in
                    HStack(spacing: 12) {
                        if editing == word.id {
                            TextField("Word", text: $editText)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .focused($editFocused)
                                .onAppear { editFocused = true }
                                .onSubmit { save(word) }
                        } else {
                            Text(word.word)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    editText = word.word
                                    editing = word.id
                                    editFocused = true
                                }
                        }
                        Spacer(minLength: 12)
                        Group {
                            if editing == word.id {
                                Text("Save")
                                    .foregroundStyle(.blue)
                                    .contentShape(Rectangle())
                                    .highPriorityGesture(TapGesture().onEnded { save(word) })
                            } else {
                                Button {
                                    dictionary.delete(word.id)
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .font(.system(size: 18))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .red)
                                }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("Remove \(word.word)")
                            }
                        }
                        .frame(width: 44, alignment: .trailing)
                    }
                    .padding(.trailing, 20)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .overlay(alignment: .bottom) {
                        if word.id != dictionary.words.last?.id {
                            Rectangle()
                                .fill(Color(uiColor: .separator))
                                .frame(height: 1 / displayScale)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 0))
                    .listRowSeparator(.hidden)
                }
                .onDelete { offsets in
                    for index in offsets { dictionary.delete(dictionary.words[index].id) }
                }
            }
        }
        .navigationTitle("Dictionary")
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(OperatorColor.background)
        .refreshable { await dictionary.sync() }
        .onAppear { Task { await dictionary.sync() } }
    }

    private var footer: String {
        if let note { return note }
        if OperatorServer.current == nil { return "Set the server under General to sync." }
        if let syncError = dictionary.syncError { return syncError }
        if dictionary.syncing || dictionary.pendingCount > 0 { return "Syncing with the server." }
        if dictionary.words.isEmpty { return "Add a name or phrase. Operator uses it when you dictate, and it syncs with the server." }
        return "Synced with the server. \(dictionary.words.count) words."
    }

    private func add() {
        note = dictionary.add(draft)
        if note == nil { draft = "" }
    }

    private func save(_ word: DictionaryWord) {
        note = dictionary.update(word.id, text: editText, apps: word.apps)
        if note == nil {
            editing = nil
            editFocused = false
        }
    }
}
