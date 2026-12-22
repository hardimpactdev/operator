import Foundation

/// Dictionary → Export/Import: one JSON file that moves the words between Macs and builds.
public enum DictionaryFile {
    public static let format = "operator-dictionary"
    public static let version = 1

    /// The export file, as the Tauri app wrote it (`JSON.stringify(…, null, 2)` plus a newline):
    /// every word in order, each with its apps (none means every app).
    public static func export(_ text: String, _ apps: DictionaryApps, app: String, exported: Date = Date()) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let words: [Ordered] = DictionaryWords.terms(text).map { word in
            let ids = DictionaryWords.appsOf(apps, word)
            guard !ids.isEmpty else { return .object([("word", .string(word))]) }
            let list = ids.map { Ordered.object([("id", .string($0)), ("name", .string(apps.names[$0] ?? $0))]) }
            return .object([("word", .string(word)), ("apps", .array(list))])
        }
        let file = Ordered.object([("format", .string(format)), ("version", .number(version)), ("app", .string(app)),
                                   ("exported", .string(iso.string(from: exported))), ("words", .array(words))])
        return file.stringify(indent: "") + "\n"
    }

    public struct Merge: Sendable, Hashable {
        public var text: String
        public var apps: DictionaryApps
        /// Words appended.
        public var added: Int
        /// Words the dictionary had.
        public var present: Int
        /// Words left out because the dictionary was full.
        public var full: Int
    }

    public static let notDictionary = "This file is not an Operator dictionary. Choose a file made with Export."
    public static let newerVersion = "This dictionary comes from a newer Operator. Update Operator to import it."

    /// Import: appends missing words (with their apps) and adds missing apps to words that already
    /// have apps. Never deletes, reorders or narrows: a word used in every app stays so, and a word
    /// with apps keeps them when the file has it for every app.
    public static func merge(_ text: String, _ apps: DictionaryApps, file: String) -> Result<Merge, DictionaryWords.DictionaryError> {
        let refused = DictionaryWords.DictionaryError(message: notDictionary)
        guard let data = StoredJSON.parse(file), let object = data.object else { return .failure(refused) }
        guard object["format"]?.string == format, let fileVersion = object["version"]?.number, let entries = object["words"]?.array else {
            return .failure(refused)
        }
        if fileVersion > Double(version) { return .failure(DictionaryWords.DictionaryError(message: newerVersion)) }
        var terms = DictionaryWords.terms(text)
        var known = Set(terms.map(DictionaryWords.key))
        var next = apps
        var added = 0, present = 0, full = 0
        for entry in entries {
            guard let entry = entry.object else { continue }
            let raw = entry["word"]?.string ?? ""
            let word = DictionaryWords.clean(String(raw.unicodeScalars.map { $0 == "," || $0 == "\n" ? " " : Character($0) }))
            if word.isEmpty { continue }
            let tags = (entry["apps"]?.array ?? []).compactMap(AppRef.init(json:)).filter { !$0.id.isEmpty }
            let k = DictionaryWords.key(word)
            if known.contains(k) {
                present += 1
                let own = next.words[k] ?? []
                guard !own.isEmpty, !tags.isEmpty else { continue }
                next.words[k] = (own + tags.map(\.id)).uniqued()
            } else {
                if terms.count >= DictionaryWords.storedLimit { full += 1; continue }
                terms.append(word)
                known.insert(k)
                added += 1
                if !tags.isEmpty { next.words[k] = tags.map(\.id).uniqued() }
            }
            for app in tags where next.words[k]?.contains(app.id) == true && next.names[app.id] == nil {
                next.names[app.id] = app.name
            }
        }
        let nextText = terms.joined(separator: "\n")
        return .success(Merge(text: nextText, apps: DictionaryWords.tidy(nextText, next), added: added, present: present, full: full))
    }

    /// "Added 42 words, 3 already there."
    public static func summary(added: Int, present: Int, full: Int) -> String {
        func words(_ n: Int) -> String { "\(n) word\(n == 1 ? "" : "s")" }
        var parts = ["Added \(words(added))"]
        if present > 0 { parts.append("\(present) already there") }
        if full > 0 { parts.append("\(words(full)) not added: the dictionary holds up to \(DictionaryWords.storedLimit)") }
        return parts.joined(separator: ", ") + "."
    }

    public static func summary(_ merge: Merge) -> String { summary(added: merge.added, present: merge.present, full: merge.full) }
}

/// JSON with keys in a given order, written like `JSON.stringify(value, null, 2)`.
enum Ordered {
    case string(String)
    case number(Int)
    case array([Ordered])
    case object([(String, Ordered)])

    func stringify(indent: String) -> String {
        let inner = indent + "  "
        switch self {
        case .string(let text): return Ordered.quote(text)
        case .number(let value): return String(value)
        case .array(let items):
            if items.isEmpty { return "[]" }
            return "[\n" + items.map { inner + $0.stringify(indent: inner) }.joined(separator: ",\n") + "\n\(indent)]"
        case .object(let fields):
            if fields.isEmpty { return "{}" }
            return "{\n" + fields.map { inner + Ordered.quote($0.0) + ": " + $0.1.stringify(indent: inner) }.joined(separator: ",\n") + "\n\(indent)}"
        }
    }

    static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case let s where s.value < 0x20: out += String(format: "\\u%04x", s.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}
