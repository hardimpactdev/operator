import Foundation

/// App tags of Dictionary words. A word with no apps is used everywhere.
public struct DictionaryApps: Sendable, Hashable, Codable {
    /// App ID → display name, for apps that have words.
    public var names: [String: String]
    /// Lowercase word → app IDs. Missing or empty means all apps.
    public var words: [String: [String]]

    public init(names: [String: String] = [:], words: [String: [String]] = [:]) {
        self.names = names
        self.words = words
    }

    public static let none = DictionaryApps()

    /// Only well-formed stored data (`readApps`).
    public init(stored value: StoredJSON?) {
        self.init()
        guard let object = value?.object else { return }
        for (id, name) in object["names"]?.object ?? [:] { if let name = name.string { names[id] = name } }
        // Sorted, so two spellings of one word resolve the same way every time.
        for (term, ids) in (object["words"]?.object ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let list = ids.array else { continue }
            let kept = list.compactMap(\.string).filter { !$0.isEmpty }
            if !kept.isEmpty { words[DictionaryWords.key(term)] = kept.uniqued() }
        }
    }

    public init(from decoder: any Decoder) throws { self.init(stored: try StoredJSON(from: decoder)) }
}

/// A word's note and sounds-like variants: when the word is meant, and how the
/// recognizer mishears it ("con", "kahn" for Conn). A heard variant makes Qwen take a closer look
/// with the note; it is never replaced by default. Stored by lowercase word in `DictionaryState.details`.
public struct DictionaryDetail: Sendable, Hashable, Codable {
    public var note: String
    public var soundsLike: [String]

    /// A note's length, and variants per word (the worker caps them too).
    public static let noteLimit = 120
    public static let variantLimit = 8

    public init(note: String = "", soundsLike: [String] = []) {
        self.note = String(note.jsTrimmed.jsWords.joined(separator: " ").prefix(Self.noteLimit))
        var seen = Set<String>()
        self.soundsLike = Array(soundsLike.map { DictionaryWords.clean($0).lowercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(Self.variantLimit))
    }

    public var isEmpty: Bool { note.isEmpty && soundsLike.isEmpty }

    /// The variants as the field shows them: comma separated.
    public var soundsLikeText: String { soundsLike.joined(separator: ", ") }

    /// Comma or newline separated variants.
    public static func variants(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ",\n"))
    }

    init?(stored value: StoredJSON?) {
        guard let object = value?.object else { return nil }
        self.init(note: object["note"]?.string ?? "", soundsLike: (object["soundsLike"]?.array ?? []).compactMap(\.string))
        if isEmpty { return nil }
    }

    var stored: StoredJSON {
        .object(["note": .string(note), "soundsLike": .array(soundsLike.map(StoredJSON.string))])
    }
}

/// The Dictionary (`dictionary.ts`): one newline-separated list of words; a word with apps is used
/// only when dictating in one of them.
public enum DictionaryWords {
    /// Words stored in total.
    public static let storedLimit = 300
    /// Words sent with one recording: all of them (Cohere takes no prompt).
    public static let recordingLimit = storedLimit

    /// The Dictionary's own app scope: an app ID and its name.
    public typealias Scope = AppRef

    public struct Change: Sendable, Hashable {
        public var text: String
        public var apps: DictionaryApps
        public var note: String?
    }

    public struct DictionaryError: Error, Sendable, Hashable { public var message: String }

    static func clean(_ term: String) -> String {
        let collapsed = term.jsTrimmed.jsWords.joined(separator: " ")
        // `.slice(0, 80)`: 80 UTF-16 units, without splitting a surrogate pair.
        var units = Array(collapsed.utf16.prefix(80))
        if let last = units.last, UTF16.isLeadSurrogate(last) { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }

    static func key(_ term: String) -> String { term.lowercased() }

    /// Words from the saved text: comma or newline separated, trimmed, without duplicates.
    public static func terms(_ text: String) -> [String] {
        var seen = Set<String>()
        return text.components(separatedBy: CharacterSet(charactersIn: ",\n")).map(clean).filter {
            !$0.isEmpty && seen.insert(key($0)).inserted
        }
    }

    public static func appsOf(_ apps: DictionaryApps, _ term: String) -> [String] { apps.words[key(term)] ?? [] }

    /// Details of words that are still in the Dictionary, without empty ones.
    static func tidyDetails(_ text: String, _ details: [String: DictionaryDetail]) -> [String: DictionaryDetail] {
        let kept = Set(terms(text).map(key))
        return details.filter { kept.contains($0.key) && !$0.value.isEmpty }
    }

    /// The details of `words`, keyed by each word as written (the worker's `dictionaryDetails`).
    public static func detailsFor(_ words: [String], _ details: [String: DictionaryDetail]) -> [String: DictionaryDetail] {
        var out: [String: DictionaryDetail] = [:]
        for word in words { if let d = details[key(word)], !d.isEmpty { out[word] = d } }
        return out
    }

    /// Words for one scope: nil is all apps (words without apps), otherwise one app ID.
    public static func termsIn(_ text: String, _ apps: DictionaryApps, scope: String?) -> [String] {
        terms(text).filter { term in
            let ids = appsOf(apps, term)
            return scope.map(ids.contains) ?? ids.isEmpty
        }
    }

    public struct AppScope: Sendable, Hashable {
        public var id: String
        public var name: String
        public var count: Int
    }

    /// Apps that have words, with their word counts, by name.
    public static func appScopes(_ text: String, _ apps: DictionaryApps) -> [AppScope] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for term in terms(text) {
            for id in appsOf(apps, term) {
                if counts[id] == nil { order.append(id) }
                counts[id, default: 0] += 1
            }
        }
        return order.map { AppScope(id: $0, name: apps.names[$0] ?? $0, count: counts[$0]!) }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    /// Words for a recording in `appId`: that app's words first, then the words for all apps.
    public static func wordsFor(_ text: String, _ apps: DictionaryApps, appId: String? = nil) -> [String] {
        let own = appId.map { termsIn(text, apps, scope: $0) } ?? []
        return Array((own + termsIn(text, apps, scope: nil)).prefix(recordingLimit))
    }

    /// Drops tags of removed words and names of apps without words.
    static func tidy(_ text: String, _ apps: DictionaryApps) -> DictionaryApps {
        var words: [String: [String]] = [:]
        var used = Set<String>()
        for term in terms(text) {
            let ids = appsOf(apps, term)
            if !ids.isEmpty { words[key(term)] = ids; used.formUnion(ids) }
        }
        return DictionaryApps(names: apps.names.filter { used.contains($0.key) }, words: words)
    }

    /// Adds words to a scope (nil: all apps). A word already used in all apps stays that way;
    /// adding a word to all apps removes its app tags.
    public static func addTerms(_ text: String, _ apps: DictionaryApps, scope: Scope?, _ values: [String]) -> Result<Change, DictionaryError> {
        let current = terms(text)
        let added = values.map(clean).filter { !$0.isEmpty }
        let next = terms((current + added).joined(separator: "\n"))
        if next.count > storedLimit { return .failure(DictionaryError(message: "The dictionary holds up to \(storedLimit) words.")) }
        var words = apps.words
        var names = apps.names
        var global: [String] = []
        for term in added {
            let k = key(term)
            let existing = current.contains { key($0) == k }
            if let scope {
                if !existing || !(words[k] ?? []).isEmpty {
                    words[k] = ((words[k] ?? []) + [scope.id]).uniqued()
                    names[scope.id] = scope.name
                } else {
                    global.append(current.first { key($0) == k }!)
                }
            } else {
                words[k] = nil
            }
        }
        let nextText = next.joined(separator: "\n")
        let note = global.isEmpty ? nil
            : "\(global.map { "“\($0)”" }.joined(separator: ", ")) \(global.count == 1 ? "is" : "are") already used in all apps."
        return .success(Change(text: nextText, apps: tidy(nextText, DictionaryApps(names: names, words: words)), note: note))
    }

    /// Removes a word from a scope. A word left without apps is deleted, never made global.
    public static func removeTerm(_ text: String, _ apps: DictionaryApps, scope: String?, _ term: String) -> Change {
        let k = key(term)
        let rest = appsOf(apps, term).filter { $0 != scope }
        var words = apps.words
        var list = terms(text)
        if scope == nil || rest.isEmpty { list.removeAll { key($0) == k }; words[k] = nil } else { words[k] = rest }
        let nextText = list.joined(separator: "\n")
        return Change(text: nextText, apps: tidy(nextText, DictionaryApps(names: apps.names, words: words)))
    }

    public struct Rename: Sendable, Hashable {
        public var text: String
        public var apps: DictionaryApps
        public var name: String
    }

    /// Renames a word in place: it keeps its position and apps. A name another word has is refused.
    public static func renameTerm(_ text: String, _ apps: DictionaryApps, from: String, to: String) -> Result<Rename, DictionaryError> {
        if to.contains(where: { $0 == "," || $0.unicodeScalars.contains("\n") }) {
            return .failure(DictionaryError(message: "A word can't contain a comma."))
        }
        let name = clean(to)
        if name.isEmpty { return .failure(DictionaryError(message: "Type a word, or use Delete word.")) }
        let k = key(from)
        let list = terms(text)
        if key(name) != k, list.contains(where: { key($0) == key(name) }) {
            return .failure(DictionaryError(message: "“\(name)” is already in the dictionary."))
        }
        var words = apps.words
        let ids = words[k]
        words[k] = nil
        if let ids, !ids.isEmpty { words[key(name)] = ids }
        let nextText = list.map { key($0) == k ? name : $0 }.joined(separator: "\n")
        return .success(Rename(text: nextText, apps: tidy(nextText, DictionaryApps(names: apps.names, words: words)), name: name))
    }

    /// Replaces a word's apps. No apps makes the word used in every app.
    public static func setWordApps(_ text: String, _ apps: DictionaryApps, _ term: String, _ chosen: [AppRef]) -> Change {
        var words = apps.words
        var names = apps.names
        let ids = chosen.map(\.id).uniqued()
        words[key(term)] = ids.isEmpty ? nil : ids
        for app in chosen { names[app.id] = app.name }
        return Change(text: text, apps: tidy(text, DictionaryApps(names: names, words: words)))
    }
}

/// `state/dictionary.json`: the words, the switch, the app tags and the sync state.
public struct DictionaryState: Sendable, Hashable, Codable {
    /// Newline-separated words.
    public var words = ""
    public var enabled = true
    public var apps = DictionaryApps.none
    public var sync = DictionarySync.State.empty
    /// Lowercase word → its note and sounds-like variants.
    public var details: [String: DictionaryDetail] = [:]
    public var extra: [String: StoredJSON] = [:]

    public init(words: String = "", enabled: Bool = true, apps: DictionaryApps = .none, sync: DictionarySync.State = .empty) {
        self.words = words; self.enabled = enabled; self.apps = apps; self.sync = sync
    }

    public init(json: [String: StoredJSON]) {
        words = json["words"]?.string ?? ""
        enabled = json["enabled"]?.bool ?? true
        apps = DictionaryApps(stored: json["apps"])
        sync = DictionarySync.State(stored: json["sync"])
        for (term, value) in json["details"]?.object ?? [:] {
            if let detail = DictionaryDetail(stored: value) { details[DictionaryWords.key(term)] = detail }
        }
        extra = json.filter { !["words", "enabled", "apps", "sync", "details"].contains($0.key) }
    }

    public var json: [String: StoredJSON] {
        var json = extra
        json["words"] = .string(words)
        json["enabled"] = .bool(enabled)
        json["apps"] = .object([
            "names": .object(apps.names.mapValues(StoredJSON.string)),
            "words": .object(apps.words.mapValues { .array($0.map(StoredJSON.string)) }),
        ])
        json["sync"] = sync.stored
        if !details.isEmpty { json["details"] = .object(details.mapValues(\.stored)) }
        return json
    }

    public init(from decoder: any Decoder) throws { self.init(json: try decoder.storedObject()) }
    public func encode(to encoder: any Encoder) throws { try StoredJSON.object(json).encode(to: encoder) }
}
