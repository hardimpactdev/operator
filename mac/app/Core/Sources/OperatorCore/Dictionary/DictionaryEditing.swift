import Foundation

/// The Dictionary page's filter (DictionaryEditor.tsx `Filter`): every word, the words used in
/// every app, or one app's words.
public enum DictionaryFilter: Sendable, Hashable {
    case all, every
    case app(AppRef)

    /// The scope new words get: nil is every app.
    public var scope: AppRef? { if case .app(let app) = self { app } else { nil } }
}

/// What the Dictionary page shows for a filter: the words, the counts, the hint and the line
/// under the words (DictionaryEditor.tsx).
public struct DictionaryListing: Sendable, Hashable {
    public struct Option: Sendable, Hashable {
        public var filter: DictionaryFilter
        public var title: String
        public var count: Int
    }

    public var filter: DictionaryFilter
    /// The words the filter shows, in order.
    public var terms: [String]
    /// Every word, and the words used in every app.
    public var all: [String]
    public var global: [String]
    /// The filter menu: All words, Every app, then the apps with words by count (and the chosen app
    /// when it has none yet).
    public var options: [Option]

    public init(_ text: String, _ apps: DictionaryApps, filter: DictionaryFilter) {
        self.filter = filter
        all = DictionaryWords.terms(text)
        global = DictionaryWords.termsIn(text, apps, scope: nil)
        switch filter {
        case .all: terms = all
        case .every: terms = global
        case .app(let app): terms = DictionaryWords.termsIn(text, apps, scope: app.id)
        }
        var scopes = DictionaryWords.appScopes(text, apps)
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name.localizedCompare($1.name) == .orderedAscending }
        if case .app(let app) = filter, !scopes.contains(where: { $0.id == app.id }) {
            scopes.append(.init(id: app.id, name: app.name, count: 0))
        }
        options = [Option(filter: .all, title: "All words", count: all.count),
                   Option(filter: .every, title: "Every app", count: global.count)]
            + scopes.map { Option(filter: .app(AppRef(id: $0.id, name: $0.name)), title: $0.name, count: $0.count) }
    }

    /// The count beside the filter.
    public var count: Int { options.first { $0.filter == filter }?.count ?? terms.count }

    public var title: String {
        switch filter {
        case .all: "All words"
        case .every: "Every app"
        case .app(let app): app.name
        }
    }

    /// Beside the filter: what a click or a new word does.
    public var hint: String {
        switch filter {
        case .all: "Click a word to rename it or choose its apps"
        case .every: "New words here are used in every app"
        case .app(let app): "New words here are used only in \(app.name)"
        }
    }

    /// Under the words, when there is no note.
    public var meta: String {
        switch filter {
        case .all: "\(all.count) words · \(global.count) used in every app"
        case .every: "\(global.count) used in every app"
        case .app(let app): "\(terms.count) only in \(app.name) · \(app.name) dictations also use the \(global.count) words for every app"
        }
    }

    /// The add field's prompt.
    public var prompt: String {
        if case .app(let app) = filter { return "Add a word for \(app.name)…" }
        return terms.isEmpty ? "Add a name or phrase" : "Add…"
    }

    /// Shown under the words while the dictionary is full and there is no note.
    public var full: String? {
        all.count >= DictionaryWords.storedLimit ? "The dictionary is full (\(DictionaryWords.storedLimit) words)." : nil
    }
}

extension DictionaryWords {
    /// The token field's new list for a filter: words it lacks are removed from the filter's scope
    /// (from every app, or from that app; a word left without apps is deleted), new words are added
    /// to the scope. The words other filters show stay as they are.
    public static func setTerms(_ text: String, _ apps: DictionaryApps, filter: DictionaryFilter, _ next: [String]) -> Result<Change, DictionaryError> {
        let shown = DictionaryListing(text, apps, filter: filter).terms
        let keys = Set(next.map(key))
        var text = text
        var apps = apps
        for term in shown where !keys.contains(key(term)) {
            let change = removeTerm(text, apps, scope: filter.scope?.id, term)
            text = change.text
            apps = change.apps
        }
        let shownKeys = Set(shown.map(key))
        let added = next.filter { !shownKeys.contains(key($0)) }
        guard !added.isEmpty else { return .success(Change(text: text, apps: apps)) }
        return addTerms(text, apps, scope: filter.scope, added)
    }
}

/// The apps the app chooser offers (DictionaryEditor.tsx `useAppChoices`, `AppPicker`).
public enum AppChoices {
    /// Apps recently dictated in first (newest first), then the installed apps by name.
    public static func choices(recent runs: [Run], installed: [AppRef]) -> [AppRef] {
        var seen = Set<String>()
        var recent: [AppRef] = []
        for run in runs {
            guard let id = run.appId, !id.isEmpty, seen.insert(id).inserted else { continue }
            recent.append(AppRef(id: id, name: run.appName.flatMap { $0.isEmpty ? nil : $0 } ?? id))
        }
        let rest = installed.filter { !seen.contains($0.id) }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        return recent + rest
    }

    /// The apps to offer below the chosen ones: not chosen, matching the search; four without a
    /// search, eight with one.
    public static func offered(_ choices: [AppRef], chosen: [String], query: String) -> [AppRef] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matching = choices.filter { !chosen.contains($0.id) && (needle.isEmpty || $0.name.lowercased().contains(needle)) }
        return Array(matching.prefix(needle.isEmpty ? 4 : 8))
    }

    /// Display names for app IDs: the dictionary's own names over the choices'.
    public static func names(_ choices: [AppRef], _ own: [String: String]) -> [String: String] {
        var names = Dictionary(choices.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        names.merge(own) { _, own in own }
        return names
    }
}

/// Dictionary → Export's file (system.rs `export_dictionary`, `write_new`).
public enum DictionaryExport {
    public static let stem = "Operator Dictionary"

    /// Creates `<folder>/<stem>.json`, or `<stem> 2.json` and so on: the first name that is free.
    /// Never overwrites.
    public static func write(_ contents: String, to folder: URL, stem: String = stem) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = Data(contents.utf8)
        for n in 1..<1000 {
            let url = folder.appending(path: n == 1 ? "\(stem).json" : "\(stem) \(n).json", directoryHint: .notDirectory)
            guard !FileManager.default.fileExists(atPath: url.path) else { continue }
            // `.withoutOverwriting`: create-new, so a file made meanwhile is never replaced.
            do {
                try data.write(to: url, options: .withoutOverwriting)
                return url
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// "Saved 12 words to Downloads/Operator Dictionary.json."
    public static func savedNote(words: Int, url: URL) -> String {
        let parts = url.pathComponents.suffix(2).joined(separator: "/")
        return "Saved \(words) word\(words == 1 ? "" : "s") to \(parts)."
    }

    /// "Could not save the dictionary in Downloads (…)."
    public static func failedNote(_ error: any Error) -> String {
        "Could not save the dictionary in Downloads (\((error as NSError).localizedDescription))."
    }
}

extension DictionaryModel {
    /// The page's listing for a filter.
    public func listing(_ filter: DictionaryFilter) -> DictionaryListing { DictionaryListing(state.words, state.apps, filter: filter) }

    /// The token field changed under a filter. A refused change (the 300-word cap) keeps the words
    /// and says why in `note`; words already used in all apps are named there too.
    public func setTerms(_ next: [String], filter: DictionaryFilter) {
        switch DictionaryWords.setTerms(state.words, state.apps, filter: filter, next) {
        case .success(let change):
            note = change.note
            apply(text: change.text, apps: change.apps)
        case .failure(let error):
            note = error.message
        }
    }

    /// Renames a word in place. Returns the new name, or why it was refused.
    public func rename(_ term: String, to name: String) -> Result<String, DictionaryWords.DictionaryError> {
        DictionaryWords.renameTerm(state.words, state.apps, from: term, to: name).map { rename in
            // The note and variants move with the word.
            var details = state.details
            if let detail = details.removeValue(forKey: DictionaryWords.key(term)) { details[DictionaryWords.key(rename.name)] = detail }
            apply(text: rename.text, apps: rename.apps, details: details)
            return rename.name
        }
    }

    /// A word's apps; none makes it a word for every app.
    public func setApps(of term: String, _ apps: [AppRef]) {
        let change = DictionaryWords.setWordApps(state.words, state.apps, term, apps)
        apply(text: change.text, apps: change.apps)
    }

    /// A word's note and sounds-like variants.
    public func detail(of term: String) -> DictionaryDetail { state.details[DictionaryWords.key(term)] ?? DictionaryDetail() }

    /// Saves a word's note and sounds-like variants; empty ones are removed.
    public func setDetail(of term: String, _ detail: DictionaryDetail) {
        var details = state.details
        details[DictionaryWords.key(term)] = detail.isEmpty ? nil : detail
        apply(text: state.words, apps: state.apps, details: details)
    }

    /// Deletes a word from every app.
    public func delete(_ term: String) {
        let change = DictionaryWords.removeTerm(state.words, state.apps, scope: nil, term)
        apply(text: change.text, apps: change.apps)
    }

    /// Dictionary → Import: merges a file made by Export (either product); never removes words.
    /// Returns the note: "Added 42 words, 3 already there.", or why the file was refused.
    public func importFile(_ contents: String) -> (note: String, ok: Bool) {
        switch DictionaryFile.merge(state.words, state.apps, file: contents) {
        case .success(let merge):
            apply(text: merge.text, apps: merge.apps)
            return (DictionaryFile.summary(merge), true)
        case .failure(let error):
            return (error.message, false)
        }
    }

    /// Dictionary → Export's contents.
    public func exportFile(app: String = "Operator", exported: Date = Date()) -> String {
        DictionaryFile.export(state.words, state.apps, app: app, exported: exported)
    }

    private func apply(text: String, apps: DictionaryApps, details: [String: DictionaryDetail]? = nil) {
        let details = DictionaryWords.tidyDetails(text, details ?? state.details)
        guard text != state.words || apps != state.apps || details != state.details else { return }
        var next = state
        next.words = text
        next.apps = apps
        next.details = details
        update(next)
    }
}
