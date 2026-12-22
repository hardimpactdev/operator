import Foundation

/// Generic Dictionary words sync with the Operator server (`dictionarySync.ts`, data and merge rules
/// only). A word without apps is generic: the same list on every signed-in app. A word tagged to
/// apps stays on this Mac.
public enum DictionarySync {
    public struct State: Sendable, Hashable, Codable {
        /// Server time of the last pull; nil until the first full list.
        public var since: Double?
        /// Lowercase spelling → server id, for generic words only.
        public var ids: [String: String]
        public var pendingPuts: [String]
        public var pendingDeletes: [String]

        public init(since: Double? = nil, ids: [String: String] = [:], pendingPuts: [String] = [], pendingDeletes: [String] = []) {
            self.since = since; self.ids = ids; self.pendingPuts = pendingPuts; self.pendingDeletes = pendingDeletes
        }

        public static let empty = State()

        /// Stored state without junk (`readSync`).
        public init(stored value: StoredJSON?) {
            self.init()
            guard let object = value?.object else { return }
            since = object["since"]?.number
            for (term, id) in object["ids"]?.object ?? [:] {
                if let id = id.string, !id.isEmpty { ids[DictionaryWords.key(term)] = id }
            }
            func list(_ value: StoredJSON?) -> [String] { (value?.array ?? []).compactMap(\.string).filter { !$0.isEmpty } }
            pendingPuts = list(object["pendingPuts"])
            pendingDeletes = list(object["pendingDeletes"])
        }

        public var stored: StoredJSON {
            .object([
                "since": since.map { $0.rounded() == $0 && abs($0) < 9e15 ? .int(Int64($0)) : .double($0) } ?? .null,
                "ids": .object(ids.mapValues(StoredJSON.string)),
                "pendingPuts": .array(pendingPuts.map(StoredJSON.string)),
                "pendingDeletes": .array(pendingDeletes.map(StoredJSON.string)),
            ])
        }

        public init(from decoder: any Decoder) throws { self.init(stored: try StoredJSON(from: decoder)) }
        public func encode(to encoder: any Encoder) throws { try stored.encode(to: encoder) }
    }

    /// A word from the server.
    public struct RemoteWord: Sendable, Hashable, Codable {
        public var id: String
        public var word: String
        public var apps: [AppRef]?
        public var deletedAt: Double?

        enum CodingKeys: String, CodingKey { case id, word, apps, deletedAt = "deleted_at" }

        public init(id: String, word: String, apps: [AppRef]? = nil, deletedAt: Double? = nil) {
            self.id = id; self.word = word; self.apps = apps; self.deletedAt = deletedAt
        }
    }

    private static func key(_ term: String) -> String { DictionaryWords.key(term) }

    /// New ids for generic words, and deletes for generic words that left or gained apps.
    public static func track(_ text: String, _ apps: DictionaryApps, _ state: State,
                             uuid: () -> String = { UUID().uuidString.lowercased() }) -> State {
        let generic = DictionaryWords.termsIn(text, apps, scope: nil)
        let genericKeys = Set(generic.map(key))
        var ids = state.ids
        var puts = state.pendingPuts
        var deletes = state.pendingDeletes
        for (term, id) in ids.sorted(by: { $0.key < $1.key }) where !genericKeys.contains(term) {
            ids[term] = nil
            puts.removeAll { $0 == id }
            if !deletes.contains(id) { deletes.append(id) }
        }
        for term in generic {
            let spelling = key(term)
            if ids[spelling] != nil { continue }
            let id = uuid()
            ids[spelling] = id
            if !puts.contains(id) { puts.append(id) }
            deletes.removeAll { $0 == id }
        }
        return State(since: state.since, ids: ids, pendingPuts: puts, pendingDeletes: deletes)
    }

    /// Generic words waiting to be sent, in Dictionary order.
    public static func pendingPutWords(_ text: String, _ state: State) -> [(id: String, word: String)] {
        DictionaryWords.terms(text).compactMap { word in
            guard let id = state.ids[key(word)], state.pendingPuts.contains(id) else { return nil }
            return (id, word)
        }
    }

    public static func notePut(_ state: State, id: String) -> State {
        var state = state
        state.pendingPuts.removeAll { $0 == id }
        return state
    }

    public static func noteDeleted(_ state: State, id: String) -> State {
        var state = state
        state.pendingDeletes.removeAll { $0 == id }
        return state
    }

    public struct Applied: Sendable, Hashable {
        public var text: String
        public var apps: DictionaryApps
        public var state: State
    }

    /// Folds a server page into the local Dictionary. Words with apps are skipped. A generic word
    /// removed on the server is removed here. App-tagged words on this Mac stay as they are.
    public static func applyRemote(_ text: String, _ apps: DictionaryApps, _ state: State, words: [RemoteWord], now: Double) -> Applied {
        let full = state.since == nil
        var nextText = text
        var nextApps = apps
        var ids = state.ids
        var puts = state.pendingPuts
        var deletes = state.pendingDeletes
        var seen = Set<String>()

        func spelling(of id: String) -> String? { ids.sorted { $0.key < $1.key }.first { $0.value == id }?.key }
        func dropGeneric(_ id: String) {
            guard let spelling = spelling(of: id) else { return }
            if let term = DictionaryWords.terms(nextText).first(where: { key($0) == spelling }),
               DictionaryWords.appsOf(nextApps, term).isEmpty {
                let removed = DictionaryWords.removeTerm(nextText, nextApps, scope: nil, term)
                nextText = removed.text
                nextApps = removed.apps
            }
            ids[spelling] = nil
            puts.removeAll { $0 == id }
        }

        for word in words {
            if let tags = word.apps, !tags.isEmpty {
                dropGeneric(word.id)
                continue
            }
            if word.deletedAt != nil {
                dropGeneric(word.id)
                deletes.removeAll { $0 == word.id }
                continue
            }
            seen.insert(word.id)
            let wordKey = key(word.word)
            if let previous = spelling(of: word.id), previous != wordKey { dropGeneric(word.id) }
            let local = DictionaryWords.terms(nextText).first { key($0) == wordKey }
            if let local, !DictionaryWords.appsOf(nextApps, local).isEmpty { continue }
            if local == nil {
                guard case .success(let added) = DictionaryWords.addTerms(nextText, nextApps, scope: nil, [word.word]) else { continue }
                nextText = added.text
                nextApps = added.apps
            }
            if let old = ids[wordKey], old != word.id { puts.removeAll { $0 == old } }
            ids[wordKey] = word.id
            puts.removeAll { $0 == word.id }
            deletes.removeAll { $0 == word.id }
        }

        if full {
            for term in DictionaryWords.termsIn(nextText, nextApps, scope: nil) {
                guard let id = ids[key(term)], !puts.contains(id), !seen.contains(id) else { continue }
                let removed = DictionaryWords.removeTerm(nextText, nextApps, scope: nil, term)
                nextText = removed.text
                nextApps = removed.apps
                ids[key(term)] = nil
            }
        }

        return Applied(text: nextText, apps: nextApps, state: State(since: now, ids: ids, pendingPuts: puts, pendingDeletes: deletes))
    }
}
