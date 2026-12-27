import SwiftUI
import AppKit
import UniformTypeIdentifiers
import DesignKit
import OperatorCore

/// The Dictionary (port of DictionaryEditor.tsx and App.tsx's Import and Export): the switch, a
/// filter (every word, the words for every app, or one app's words), and the words as tokens, each
/// with the icons of the apps it is limited to. A click on a word opens a popover to rename it,
/// change its apps, make it a word for every app, or delete it. Import and Export sit in the top
/// bar, also while the switch is off.
struct DictionaryPage: View {
    @Bindable var model: AppModel
    @State private var filter: DictionaryFilter = .all
    /// The word whose popover is open.
    @State private var editing: String?
    @State private var suggestions: [DictionarySuggestion] = []
    @State private var savingSuggestion = false
    @State private var suggestionError: String?

    private struct SuggestionInput: Equatable {
        let dictionary: DictionaryState
        let revision: Int
    }
    /// The last import or export: what happened, and whether it worked.
    @State private var fileNote: (text: String, ok: Bool)?

    init(model: AppModel) { self.model = model }

    private var dictionary: DictionaryModel { model.dictionary }

    var body: some View {
        let busy = model.coordinator.isBusy
        let listing = dictionary.listing(filter)
        GroupsPage(title: Page.dictionary.pageTitle, notices: notices) {
            KitToolbarGroup {
                KitToolbarButton("Import", help: "Add the words from a dictionary file") { importFile() }
                    .disabled(busy)
                KitToolbarButton("Export", help: "Save the dictionary to Downloads") { exportFile() }
                    .disabled(dictionary.terms.isEmpty)
            }
        } content: {
            KitGroup(footer: "Words without an app icon apply everywhere. Click a word to add common mishearings or explain when to use it.") {
                KitRow("Use dictionary") {
                    KitSwitch("Use dictionary", isOn: $model.dictionaryEnabled).disabled(busy)
                }
                if dictionary.enabled {
                    KitRow("Learn from corrections",
                           detail: "After pasting, notice when you fix a word in the same field. Checked on this Mac only.") {
                        KitSwitch("Learn from corrections", isOn: $model.settings.learnFromCorrections)
                    }
                    KitRow("Show", detail: listing.hint) {
                        KitPicker(selection: Binding(get: { filter }, set: choose),
                                  options: listing.options.map { ($0.filter, "\($0.title)  \($0.count)") })
                            .disabled(busy)
                            .accessibilityLabel("Show words for")
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        KitTokenField(tokens: Binding(get: { listing.terms }, set: { dictionary.setTerms($0, filter: filter) }),
                                      prompt: listing.prompt,
                                      onSelect: { word in editing = editing == word ? nil : word }) { word in
                            token(word)
                        }
                        .disabled(busy)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: dictionary.note ?? listing.meta)
                            if model.settings.server.usesOperator {
                                if let error = model.server.syncError {
                                    Text(verbatim: error)
                                } else if let date = model.server.lastSynced {
                                    Text("Last synced \(Text(date, style: .relative)) ago")
                                }
                            }
                            if dictionary.note == nil, let full = listing.full { Text(verbatim: full) }
                        }
                        .font(.kitDetail)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, Kit.rowInset)
                        .padding(.bottom, 10)
                    }
                }
            }
            if dictionary.enabled {
                let visible = suggestions.filter { item in
                    switch filter {
                    case .all: true
                    case .every: item.apps.isEmpty
                    case .app(let app): item.apps.contains(app.id)
                    }
                }
                if !visible.isEmpty {
                    KitGroup("Suggestions", footer: "Based on corrections you made on this Mac. Adding a spelling lets cleanup consider it in context.") {
                        ForEach(visible) { item in
                            KitRow(item.heard == item.term ? "“\(item.term)”" : "“\(item.heard)” → “\(item.term)”", detail: suggestionDetail(item)) {
                                HStack(spacing: 8) {
                                    Button("Dismiss") { respond(to: item, accept: false) }
                                        .buttonStyle(.kit)
                                        .accessibilityLabel("Dismiss suggestion for \(item.heard)")
                                    Button(item.acceptTitle) {
                                        respond(to: item, accept: true)
                                    }
                                    .buttonStyle(.kitPrimary)
                                    .accessibilityLabel(item.isNewWord ? "Add \(item.term) to the dictionary"
                                                        : "Add \(item.heard) as a possible match for \(item.term)")
                                }
                            }
                        }
                    }
                    .disabled(busy || savingSuggestion || editing != nil)
                }
            }
        }
        .task(id: SuggestionInput(dictionary: dictionary.state, revision: model.history.suggestionRevision)) {
            await refreshSuggestions()
        }
        #if DEBUG
        .onAppear(perform: showDemo)
        #endif
    }

    private func suggestionDetail(_ item: DictionarySuggestion) -> String {
        let apps = item.apps.map { item.addedIn?.name ?? dictionary.appName($0) }
        return "\(item.count) recordings · " + (apps.isEmpty ? "Every app" : apps.joined(separator: ", "))
    }

    private func refreshSuggestions() async {
        guard dictionary.enabled, let archive = model.history.archive else { suggestions = []; return }
        let state = dictionary.state
        do {
            let next = try await Task.detached(priority: .utility) { try archive.dictionarySuggestions(in: state) }.value
            guard !Task.isCancelled else { return }
            suggestions = next
        } catch {
            guard !Task.isCancelled else { return }
            suggestions = []
            suggestionError = "Could not read dictionary suggestions."
        }
    }

    private func respond(to item: DictionarySuggestion, accept: Bool) {
        guard !savingSuggestion else { return }
        savingSuggestion = true
        suggestionError = nil
        Task {
            defer { savingSuggestion = false }
            do {
                if accept {
                    try await dictionary.accept(item, from: model.history)
                } else {
                    try await model.history.dismiss(item)
                }
                suggestions.removeAll { $0.id == item.id }
            } catch {
                suggestionError = "Could not save this suggestion. \(error)"
                await refreshSuggestions()
            }
        }
    }

    /// A word, then up to three app icons; its popover opens on a click.
    private func token(_ word: String) -> some View {
        let ids = dictionary.apps(of: word)
        return HStack(spacing: 6) {
            Text(verbatim: word)
            AppStack(ids: ids, names: names, size: 16) { ZStack { Color.kitSurface; Color.kitTile } }
                .fixedSize()
                .padding(.trailing, ids.count > 3 ? 0 : -4)
        }
        .accessibilityLabel(ids.isEmpty ? "\(word), used in every app"
                            : "\(word), used in \(ids.map { names[$0] ?? $0 }.joined(separator: ", "))")
        .popover(isPresented: Binding(get: { editing == word }, set: { if !$0, editing == word { editing = nil } }),
                 arrowEdge: .bottom) {
            WordPopover(word: word, dictionary: dictionary, choices: choices, names: names) { renamed in
                // Keep the popover on the renamed word, unless it is closing.
                if editing == word { editing = renamed }
            } close: {
                editing = nil
            }
            // The token limits text to one line. The editor needs room for its instructions.
            .lineLimit(nil)
        }
    }

    private var choices: [AppRef] { InstalledAppList.shared.choices(recent: model.history.dictations) }
    private var names: [String: String] { AppChoices.names(choices, dictionary.state.apps.names) }

    private func choose(_ next: DictionaryFilter) {
        filter = next
        dictionary.note = nil
    }

    private var notices: [PageNotice] {
        var notices = model.notices
        if let suggestionError {
            notices.insert(PageNotice(id: "dictionary-suggestion", text: suggestionError, tone: .warning), at: 0)
        }
        if let fileNote {
            notices.insert(PageNotice(id: "dictionary-file", text: fileNote.text, icon: fileNote.ok ? .info : .warning,
                                      tone: fileNote.ok ? .info : .warning), at: 0)
        }
        return notices
    }

    // MARK: Import and Export

    /// Dictionary → Import: an open panel, then `DictionaryFile.merge`; never removes words.
    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Choose a dictionary file made with Export."
        panel.prompt = "Import"
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                let contents = try String(contentsOf: url, encoding: .utf8)
                let result = dictionary.importFile(contents)
                fileNote = (result.note, result.ok)
            } catch {
                fileNote = (DictionaryFile.notDictionary, false)
            }
        }
        if let window = model.window { panel.beginSheetModal(for: window, completionHandler: finish) } else { finish(panel.runModal()) }
    }

    /// Dictionary → Export: `Operator Dictionary.json` in Downloads (" 2", " 3"… instead of
    /// overwriting), shown in Finder.
    private func exportFile() {
        let contents = dictionary.exportFile()
        let count = dictionary.terms.count
        let folder = exportFolder
        Task.detached(priority: .userInitiated) {
            let note: (String, Bool)
            do {
                let url = try DictionaryExport.write(contents, to: folder)
                note = (DictionaryExport.savedNote(words: count, url: url), true)
                // Showing it in Finder is a courtesy; the export already worked.
                await MainActor.run { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            } catch {
                note = (DictionaryExport.failedNote(error), false)
            }
            await MainActor.run { fileNote = note }
        }
    }

    /// `~/Downloads`; the demo writes to a folder in /tmp instead.
    private var exportFolder: URL {
        if let services = model.services { return services.paths.home.appending(path: "Downloads", directoryHint: .isDirectory) }
        return FileManager.default.temporaryDirectory.appending(path: "operator-demo-downloads", directoryHint: .isDirectory)
    }

    #if DEBUG
    /// OPERATOR_UI_DICT_FILTER=<app ID>, OPERATOR_UI_DICT_WORD=<word> (its popover open) and
    /// OPERATOR_UI_DICT_NOTE=import|refused (an import's note) for the demo's snapshots.
    private func showDemo() {
        guard MacDemo.enabled else { return }
        let environment = ProcessInfo.processInfo.environment
        if let id = environment["OPERATOR_UI_DICT_FILTER"] {
            filter = .app(AppRef(id: id, name: dictionary.appName(id)))
        }
        switch environment["OPERATOR_UI_DICT_NOTE"] {
        case "import": fileNote = (DictionaryFile.summary(added: 42, present: 3, full: 0), true)
        case "refused": fileNote = (DictionaryFile.notDictionary, false)
        default: break
        }
        if !MacDemo.snapshotting, let word = environment["OPERATOR_UI_DICT_WORD"] {
            // After the window is up: a popover needs one.
            Task {
                try? await Task.sleep(for: .seconds(1.0))
                editing = word
            }
        }
    }
    #endif
}

/// A word's popover (DictionaryEditor.tsx `WordApps`): the name at the top is a field (saved on
/// Return, when it loses focus and when the popover closes; a name another word has is refused),
/// then its note and sounds-like variants (Qwen's closer look), then its apps with
/// the chooser, "Use in every app", and Delete word.
struct WordPopover: View {
    let word: String
    let dictionary: DictionaryModel
    let choices: [AppRef]
    let names: [String: String]
    let renamed: (String) -> Void
    let close: () -> Void
    @State private var name: String
    @State private var error: String?
    @State private var query = ""
    @State private var note: String
    @State private var soundsLike: String
    @FocusState private var nameFocused: Bool

    init(word: String, dictionary: DictionaryModel, choices: [AppRef], names: [String: String],
         renamed: @escaping (String) -> Void, close: @escaping () -> Void) {
        self.word = word
        self.dictionary = dictionary
        self.choices = choices
        self.names = names
        self.renamed = renamed
        self.close = close
        _name = State(initialValue: word)
        let detail = dictionary.detail(of: word)
        _note = State(initialValue: detail.note)
        _soundsLike = State(initialValue: detail.soundsLikeText)
    }

    var body: some View {
        let ids = dictionary.apps(of: word)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                KitToolbarGroup {
                    TextField("Word", text: $name)
                        .textFieldStyle(.plain)
                        .font(.kitTitle)
                        .focused($nameFocused)
                        .padding(.horizontal, 11)
                        .frame(height: Kit.toolbarGroupHeight - 4)
                        .onSubmit(commit)
                        .onChange(of: name) { error = nil }
                        .onChange(of: nameFocused) { _, focused in if !focused { commit() } }
                        .accessibilityLabel("Word")
                }
                Text(verbatim: error ?? (ids.isEmpty ? "Used in every app." : "Used only when you dictate in these apps."))
                    .font(.kitDetail)
                    .foregroundStyle(error == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.kitErrorText))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Kit.rowInset)
            .padding(.top, Kit.rowInset)
            .padding(.bottom, 8)
            VStack(alignment: .leading, spacing: 6) {
                DetailField(label: "Commonly mistaken for", prompt: "Mishearings separated by commas", text: $soundsLike, submit: saveDetail)
                DetailField(label: "When to use", prompt: "Optional context or example", text: $note, submit: saveDetail)
                Text("Use up to eight mishearings of one to three words each. Cleanup checks the sentence before changing a spelling.")
                    .font(.kitDetail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Kit.rowInset)
            .padding(.bottom, 8)
            AppsChooser(chosen: Binding(get: { ids.map { AppRef(id: $0, name: names[$0] ?? $0) } },
                                        set: { dictionary.setApps(of: word, $0) }),
                        query: $query, choices: choices)
            if !ids.isEmpty && query.trimmingCharacters(in: .whitespaces).isEmpty {
                EveryAppRow { dictionary.setApps(of: word, []) }
            }
            PopoverFooter {
                Button("Delete word", role: .destructive) {
                    close()
                    dictionary.delete(word)
                }
                .buttonStyle(.plain)
                .font(.kitLabel)
                .foregroundStyle(Color.kitErrorText)
                Spacer()
                Button("Done") { saveDetail(); close() }.buttonStyle(.kitPrimary).keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 300)
        .onDisappear {
            saveDetail()
            commit()
        }
    }

    /// Saves the note and sounds-like variants under the current word (before a rename moves them).
    private func saveDetail() {
        guard dictionary.terms.contains(word) else { return }
        let next = DictionaryDetail(note: note, soundsLike: DictionaryDetail.variants(soundsLike))
        if next != dictionary.detail(of: word) { dictionary.setDetail(of: word, next) }
    }

    /// Saves a new name; the word keeps its place and apps.
    private func commit() {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != word, dictionary.terms.contains(word) else { return }
        switch dictionary.rename(word, to: name) {
        case .success(let next): renamed(next)
        case .failure(let failure): error = failure.message
        }
    }
}

/// A labelled field of the word popover, styled like `KitTextField`. One line: the offscreen
/// snapshot does not size a wrapping field (2026-11-03).
private struct DetailField: View {
    let label: String
    let prompt: String
    @Binding var text: String
    let submit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.kitDetail).foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .font(.kitBody)
                .focused($focused)
                .onSubmit(submit)
                .onChange(of: focused) { _, now in if !now { submit() } }
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
                .background(Color.kitRaised, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(focused ? Color.primary.opacity(0.35) : Color.kitBorder, lineWidth: focused ? 1 : 0.5)
                }
                .accessibilityLabel(label)
        }
    }
}

/// "Use in every app": takes a word's apps away.
private struct EveryAppRow: View {
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 5, style: .continuous).fill(Color.kitTile)
                    KitIconImage(.globe, size: 11).foregroundStyle(.secondary)
                }
                .frame(width: 20, height: 20)
                Text("Use in every app").font(.kitLabel).frame(maxWidth: .infinity, alignment: .leading)
                KitIconImage(.plus, size: 11).foregroundStyle(hovering ? .secondary : .tertiary).frame(width: 22, height: 22)
            }
            .padding(.horizontal, Kit.rowInset)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: Kit.Radius.control, style: .continuous)
                .fill(hovering ? Color.kitHover : .clear).padding(.horizontal, 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
