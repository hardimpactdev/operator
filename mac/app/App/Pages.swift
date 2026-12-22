import SwiftUI
import DesignKit
import OperatorCore

/// One page in the shell's container.
struct PageView: View {
    let page: Page
    @Bindable var model: AppModel

    var body: some View {
        switch page {
        case .setup: SetupPage(model: model)
        case .transcriptions: TranscriptionsPage(model: model)
        case .dictionary: DictionaryPage(model: model)
        case .settings: SettingsPage(model: model)
        case .commands: CommandsPage(model: model)
        case .saved: SavedCommandsPage(model: model)
        case .triggers: TriggersPage(model: model)
        }
    }
}

/// The page's bar: its title at `columnContent`, an optional toolbar group `columnMargin` from the
/// trailing edge.
struct PageBar<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack {
            Text(title).font(.kitTitle)
            Spacer()
            trailing
        }
        .padding(.leading, Kit.columnContent)
        .padding(.trailing, Kit.columnMargin)
        .frame(height: Kit.containerBarHeight)
    }
}

/// A page of groups: a centred column at most `readableWidth` wide, scrolling under the bar. The
/// page's notices come first.
struct GroupsPage<Content: View, Trailing: View>: View {
    let title: String
    var notices: [PageNotice] = []
    /// A view `.id` to scroll to when the page appears (the demo's snapshots).
    var scrollTo: String?
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    PageNotices(notices: notices)
                    content
                }
                .frame(maxWidth: Kit.readableWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, Kit.columnMargin)
                .padding(.top, Kit.columnMargin)
                .padding(.bottom, 28)
            }
            .onAppear { if let scrollTo { proxy.scrollTo(scrollTo, anchor: .top) } }
        }
        .scrollIndicators(.never)
        .kitBottomFade()
        .kitTopBar { PageBar(title: title) { trailing } }
        .background(Color.kitContent)
    }
}

/// An empty page: one quiet line and one hint, centred.
struct EmptyPage<Trailing: View>: View {
    let page: Page
    let title: String
    let hint: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(spacing: Kit.Space.xs) {
            KitIconImage(page.icon, size: 22)
                .foregroundStyle(.tertiary)
                .padding(.bottom, Kit.Space.m)
            Text(title).font(.kitLabel).foregroundStyle(.secondary)
            Text(hint).font(.kitDetail).foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .kitTopBar { PageBar(title: page.pageTitle) { trailing } }
        .background(Color.kitContent)
    }
}

// MARK: Transcriptions

/// The transcript feed with ⌘F search: the search icon (or ⌘F) swaps the title for a search field;
/// Escape closes and clears it.
struct TranscriptionsPage: View {
    @Bindable var model: AppModel
    @State private var searching = false
    @State private var query = ""
    @State private var archived: [Run]?
    @State private var nextCursor: Int64?
    @State private var pageStarts: [Int64?] = [nil]
    @State private var loadingArchive = false
    @State private var archiveError: String?


    var body: some View {
        let runs = archived ?? model.history.dictations
        let notices = model.notices
        TranscriptListView(runs: runs, query: searching ? query : "", shortcut: model.shortcut, review: model.review,
                           faults: model.history.faults, markCorrect: model.markCorrect, copy: model.copy) {
            if !notices.isEmpty {
                PageNotices(notices: notices).padding(.bottom, Kit.columnMargin)
            }
            if let archiveError { KitNotice(archiveError, tone: .error) }
            HStack {
                if archived != nil {
                    Button("Newest") { archived = nil; pageStarts = [nil]; nextCursor = nil }
                    if pageStarts.count > 1 {
                        Button("Newer") { pageStarts.removeLast(); loadArchive(before: pageStarts.last ?? nil) }
                    }
                    if let nextCursor { Button("Older") { pageStarts.append(nextCursor); loadArchive(before: nextCursor) } }
                } else {
                    Button("Browse archive") { pageStarts = [nil]; loadArchive(before: nil) }
                }
                Spacer()
                Text(archived == nil ? "Recent transcriptions" : "Archive · page \(pageStarts.count)").font(.kitDetail).foregroundStyle(.secondary)
            }.disabled(loadingArchive).padding(.bottom, 12)
        }
        .onChange(of: model.history.archiveDeletionRevision) { _, _ in
            if archived != nil { loadArchive(before: pageStarts.last ?? nil) }
        }
        .onChange(of: query) { _, _ in
            if archived != nil { pageStarts = [nil]; loadArchive(before: nil) }
        }
        .kitTopBar { bar(hasRuns: !runs.isEmpty) }
        .background(Color.kitContent)
        #if DEBUG
        .onAppear { if let search = MacDemo.search { searching = true; query = search } }
        #endif
    }

    private func loadArchive(before: Int64?) {
        guard let archive = model.history.archive else { archiveError = model.history.saveError ?? "Archive unavailable"; return }
        let search = searching ? query : ""
        loadingArchive = true
        Task {
            await model.history.flush()
            do {
                let page = try await Task.detached { try archive.page(before: before, query: search) }.value
                guard search == (searching ? query : "") else { return }
                archived = page.runs; nextCursor = page.next; archiveError = nil
                await model.history.loadFaults(for: page.runs)
            } catch { archiveError = "Archive could not be read: \(error)" }
            loadingArchive = false
        }
    }

    private func bar(hasRuns: Bool) -> some View {
        HStack(spacing: 8) {
            if searching {
                KitHeaderSearchField(text: $query, prompt: "Search transcriptions") {
                    searching = false
                    query = ""
                }
            } else {
                Text(Page.transcriptions.pageTitle).font(.kitTitle)
                    .help(todaySummary ?? "")
                Spacer()
                if hasRuns {
                    KitToolbarGroup {
                        KitToolbarButton(icon: .search, help: "Search (⌘F)") { searching = true }
                            .keyboardShortcut("f")
                    }
                }
            }
        }
        // The title lines up with the rows' content; the search field and the toolbar group with the
        // rows' edges.
        .padding(.leading, searching ? Kit.columnMargin : Kit.columnContent)
        .padding(.trailing, Kit.columnMargin)
        .frame(height: Kit.containerBarHeight)
    }

    /// "Today · 4 transcriptions · 212 words", as the Tauri app's header showed it; the bar holds
    /// only the title, so it is the title's tooltip.
    private var todaySummary: String? {
        let today = model.history.dictations.filter { Transcripts.dayLabel($0.created) == "Today" }
        guard !today.isEmpty else { return nil }
        let words = today.reduce(0) { $0 + Transcripts.wordCount($1.text) }
        return "Today · \(today.count) transcription\(today.count == 1 ? "" : "s") · \(words.formatted()) words"
    }
}

// MARK: Dictionary

// The Dictionary page is in Dictionary/DictionaryPage.swift.

// MARK: Set up

// The Set up page is in Setup/SetupPage.swift.
