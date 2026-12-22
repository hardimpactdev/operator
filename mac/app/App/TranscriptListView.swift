import SwiftUI
import AppKit
import DesignKit
import OperatorCore

/// Transcripts as a calm feed, grouped by day on the main page and flat in the flyout (port of
/// TranscriptList.tsx). A row: the app's icon (26 pt tile), the text, and a detail line with the
/// app, the page title, the time (its tooltip: words, speech length, processing time), the
/// language when it is not English, and "Not pasted". Clicking the text copies it and shows
/// “Copied” for 1.2 seconds. The separate trailing review button never copies. Matches of `query` are marked.
///
/// The Transcriptions page and the menu-bar panel both use it. It scrolls by itself and ends in
/// the bottom fade; put it under a `kitTopBar`. `header` sits above the first day (notices).
struct TranscriptListView<Header: View>: View {
    let runs: [Run]
    var query: String = ""
    /// The empty list's hint names the dictation shortcut.
    var shortcut: Shortcut = .default
    /// Copies a transcript (the app copies through operator-native).
    let copy: (String) -> Void
    var fadesBottom = true
    var topPadding = Kit.columnMargin
    var separatesRows = false
    var review: ((Run) -> Void)?
    /// Where each run went wrong, if marked; rows show "Correct" or "Needs changes".
    var faults: [String: TranscriptArchive.Fault.Source] = [:]
    var markCorrect: ((Run) -> Void)?
    @ViewBuilder var header: Header

    @State private var copiedID: String?
    @State private var copyGeneration = 0
    @State private var prepared = PreparedTranscripts()
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar

    init(runs: [Run], query: String = "", shortcut: Shortcut = .default, fadesBottom: Bool = true, topPadding: CGFloat = Kit.columnMargin, separatesRows: Bool = false, review: ((Run) -> Void)? = nil,
         faults: [String: TranscriptArchive.Fault.Source] = [:], markCorrect: ((Run) -> Void)? = nil, copy: @escaping (String) -> Void,
         @ViewBuilder header: () -> Header) {
        self.review = review
        self.faults = faults
        self.markCorrect = markCorrect
        self.runs = runs
        self.query = query
        self.shortcut = shortcut
        self.copy = copy
        self.fadesBottom = fadesBottom
        self.topPadding = topPadding
        self.separatesRows = separatesRows
        self.header = header()
    }

    var body: some View {
        let days = prepared.days
        KitScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                LazyVStack(alignment: .leading, spacing: separatesRows ? 0 : 2) {
                    if separatesRows {
                        ForEach(prepared.rows) { run in
                            transcript(run)
                            if run.id != prepared.rows.last?.id {
                                Rectangle().fill(Color.kitSeparator).frame(height: 0.5)
                            }
                        }
                    } else {
                        ForEach(days, id: \.label) { day in
                            Section {
                                ForEach(day.runs) { run in transcript(run) }
                            } header: {
                                dayHeader(day.label, first: day.label == days.first?.label)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, separatesRows ? 0 : Kit.columnMargin)
            .padding(.top, topPadding)
            .padding(.bottom, 28)
        }
        .scrollIndicators(.never)
        .kitBottomFade(height: fadesBottom ? 28 : 0)
        .overlay {
            if runs.isEmpty {
                TranscriptsEmpty(shortcut: shortcut)
            } else if prepared.input != nil && days.isEmpty {
                Text("No transcriptions match “\(query.trimmingCharacters(in: .whitespacesAndNewlines))”.")
                    .font(.kitLabel).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
        }
        .task(id: TranscriptPreparation(runs: runs, query: query, locale: locale, calendar: calendar)) {
            let input = TranscriptPreparation(runs: runs, query: query, locale: locale, calendar: calendar)
            let next = await Task.detached(priority: .userInitiated) {
                PreparedTranscripts(input: input)
            }.value
            guard !Task.isCancelled else { return }
            prepared = next
        }
        .task(id: copyGeneration) {
            guard copiedID != nil else { return }
            do { try await Task.sleep(for: .seconds(1.2)) }
            catch { return }
            copiedID = nil
            #if DEBUG
            PanelsDemo.copyFeedback(false)
            #endif
        }
    }

    private func transcript(_ run: PreparedTranscripts.Row) -> some View {
        TranscriptRow(row: run, query: query, copied: copiedID == run.id, fullWidth: separatesRows, review: review.map { action in { action(run.run) } },
                      fault: faults[run.id], markCorrect: markCorrect.map { action in { action(run.run) } }) {
            copy(run.text)
            copiedID = run.id
            copyGeneration += 1
            #if DEBUG
            PanelsDemo.copiedText = run.text
            PanelsDemo.copyFeedback(true)
            #endif
        }
        .panelCaptureBounds("transcription-\(run.id)", enabled: separatesRows)
    }

    private func dayHeader(_ label: String, first: Bool) -> some View {
        Text(verbatim: label)
            .font(.kitSection)
            .foregroundStyle(.secondary)
            .padding(.leading, Kit.rowInset)
            .padding(.top, first ? 2 : Kit.Space.xxl)
            .padding(.bottom, Kit.Space.xs)
    }
}

extension TranscriptListView where Header == EmptyView {
    init(runs: [Run], query: String = "", shortcut: Shortcut = .default, fadesBottom: Bool = true, topPadding: CGFloat = Kit.columnMargin, separatesRows: Bool = false, review: ((Run) -> Void)? = nil,
         faults: [String: TranscriptArchive.Fault.Source] = [:], markCorrect: ((Run) -> Void)? = nil, copy: @escaping (String) -> Void) {
        self.init(runs: runs, query: query, shortcut: shortcut, fadesBottom: fadesBottom, topPadding: topPadding, separatesRows: separatesRows,
                  review: review, faults: faults, markCorrect: markCorrect, copy: copy) { EmptyView() }
    }
}

/// Sibling copy and review buttons prevent review clicks from triggering copy.
private struct TranscriptRow: View {
    let row: PreparedTranscripts.Row
    private var run: Run { row.run }
    let query: String
    let copied: Bool
    var fullWidth = false
    var review: (() -> Void)?
    var fault: TranscriptArchive.Fault.Source?
    var markCorrect: (() -> Void)?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
        Button(action: action) {
            // The first line's cap height starts at the icon's top edge, however many lines follow.
            HStack(alignment: .capTop, spacing: fullWidth ? Kit.Space.m : 10) {
                AppIconTile(appId: run.appId, appName: run.appName, size: 26)
                    .frame(width: fullWidth ? MenuBarPanelLayout.controlWidth : nil)
                    .panelCaptureBounds("leading-transcription-\(run.id)", enabled: fullWidth)
                    // The visible app artwork sits slightly inside its image frame.
                    .alignmentGuide(.capTop) { $0[.top] + 1.5 }
                VStack(alignment: .leading, spacing: 4) {
                    Text(Highlight.text(run.text.isEmpty ? (run.extra["interrupted"] == nil ? "No speech detected" : "Interrupted dictation · no final result") : run.text, query: query))
                        .font(.kitBody)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(fullWidth ? 5 : nil)
                        .truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .panelCaptureBounds("text-transcription-\(run.id)", enabled: fullWidth)
                    details
                }
                .alignmentGuide(.capTop) { $0[.firstTextBaseline] - CapTop.body }

            }
            .panelCaptureBounds("content-transcription-\(run.id)", enabled: fullWidth)
            .padding(.leading, fullWidth ? Kit.columnMargin : Kit.rowInset)
            .padding(.vertical, Kit.rowInset)
            .contentShape(RoundedRectangle(cornerRadius: fullWidth ? 0 : Kit.Radius.row, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("Copy transcription")
        .accessibilityLabel("Copy transcription: \(String(run.text.prefix(80)))")
        .accessibilityValue(copied ? "Copied" : "")
        .accessibilityIdentifier("copy-transcription-\(run.id)")
        if let review {
            Menu {
                if let markCorrect {
                    Button(action: markCorrect) {
                        if fault == .neither { Label("Marked as correct", systemImage: "checkmark") } else { Text("Mark as correct") }
                    }.disabled(fault == .neither)
                }
                Button("Review transcription…", action: review)
            } label: { KitIconImage(.more, size: 13).frame(width: MenuBarPanelLayout.controlWidth, height: 28).contentShape(Rectangle()) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .foregroundStyle(.secondary)
                .help("Grade or review this transcription")
                .accessibilityLabel("Transcription actions: \(String(run.text.prefix(80)))")
                .accessibilityIdentifier("review-transcription-\(run.id)")
                .panelCaptureBounds("trailing-transcription-\(run.id)", enabled: fullWidth)
                .padding(.top, 6).padding(.trailing, fullWidth ? Kit.columnMargin : Kit.rowInset)
        }
        }
        .background(hovering ? Color.kitHover : .clear, in: RoundedRectangle(cornerRadius: fullWidth ? 0 : Kit.Radius.row, style: .continuous))
        .onHover { hovering = $0 }
        #if DEBUG
        .onAppear {
            if MacDemo.enabled, TranscriptReviewProbe.output != nil, let review {
                TranscriptReviewProbe.rowActions[run.id] = (action, review)
            }
        }
        .onDisappear { TranscriptReviewProbe.rowActions[run.id] = nil }
        #endif
    }

    /// App, time and tags share one bottom detail row.
    private var details: some View {
        HStack(spacing: 6) {
            if !row.source.isEmpty {
                Text(Highlight.text(row.source, query: query))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                    .help(row.source)
                Text(verbatim: "·").foregroundStyle(.tertiary)
            }
            if copied { Text("Copied").foregroundStyle(.primary).accessibilityLabel("Transcription copied") }
            else { time }
            tags
        }
        .font(.kitDetail)
        .foregroundStyle(.secondary)
    }

    private var time: some View {
        Text(verbatim: fullWidth ? row.panelTimestamp : row.clock)
            .monospacedDigit()
            .fixedSize()
            .help(row.help)
    }

    @ViewBuilder private var tags: some View {
        if let language = row.language { Tag(language) }
        if run.delivery == .notPasted { Tag("Not pasted").help(AppTexts.notPastedHelp) }
        if let fault {
            Tag(fault == .neither ? "Correct" : "Needs changes")
                .help(fault == .neither ? "Marked as correct" : "Marked as wrong in review")
        }
    }
}

/// Date parsing, grouping and tooltip construction run only when the source changes, on a
/// worker. Copy/hover state and a tab switch never repeat this work on the main thread.
private struct TranscriptPreparation: Hashable, Sendable {
    let runs: [Run]
    let query: String
    let locale: Locale
    let calendar: Calendar
    let day: Date

    init(runs: [Run], query: String, locale: Locale, calendar: Calendar) {
        self.runs = runs
        self.query = query
        self.locale = locale
        self.calendar = calendar
        day = calendar.startOfDay(for: Date())
    }
}

private struct PreparedTranscripts: Sendable {
    struct Row: Identifiable, Sendable {
        let run: Run
        let source: String
        let clock: String
        let panelTimestamp: String
        let help: String
        let language: String?
        var id: String { run.id }
        var text: String { run.text }
    }
    struct Day: Sendable {
        let label: String
        var runs: [Row]
    }
    var input: TranscriptPreparation?
    var rows: [Row] = []
    var days: [Day] = []

    init() {}

    init(input: TranscriptPreparation) {
        self.input = input
        let dates = Transcripts.Dates(now: input.day, calendar: input.calendar, locale: input.locale)
        for run in Transcripts.filter(input.runs, query: input.query) {
            let stamp = dates.row(run.created)
            let row = Row(run: run,
                          source: [run.appName, run.place].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · "),
                          clock: stamp.clock, panelTimestamp: stamp.panel,
                          help: AppTexts.runDetails(run), language: AppTexts.languageLabel(run.language))
            rows.append(row)
            if days.last?.label == stamp.day {
                days[days.count - 1].runs.append(row)
            } else {
                days.append(Day(label: stamp.day, runs: [row]))
            }
        }
    }
}

/// A small fact about a row: the language, "Not pasted".
private struct Tag: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(verbatim: text)
            .font(.kitDetail.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .frame(height: 18)
            .background(Color.kitTile, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .fixedSize()
    }
}

/// No transcripts yet: how to start, with the shortcut as key caps.
struct TranscriptsEmpty: View {
    let shortcut: Shortcut

    var body: some View {
        VStack(spacing: Kit.Space.xs) {
            KitIconImage(.transcript, size: 22).foregroundStyle(.tertiary).padding(.bottom, Kit.Space.m)
            Text("No transcriptions yet").font(.kitLabel).foregroundStyle(.secondary)
            let hint = AppTexts.emptyHint(shortcut)
            HStack(spacing: Kit.Space.xs) {
                Text(verbatim: hint.start)
                KitKeyCap(KeyCaps.label(hint.key))
                Text(verbatim: "in any app to start dictating.")
            }
            Text(verbatim: shortcut.parts.finish)
        }
        .font(.kitDetail)
        .foregroundStyle(.tertiary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
    }
}

/// The top of the capital letters of a row's first line: rows with a leading icon align it with
/// the icon's top edge, from the font's cap height rather than a fixed offset.
extension VerticalAlignment {
    private enum CapTopAlignment: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.top] }
    }
    static let capTop = VerticalAlignment(CapTopAlignment.self)
}

enum CapTop {
    /// `Font.kitBody`'s cap height (the system font at 14 pt).
    static let body = NSFont.systemFont(ofSize: 14).capHeight
}

/// Key labels for `KitKeyCap`: "right ⌥" becomes one cap, "Right ⌥".
enum KeyCaps {
    static func label(_ keys: String) -> String {
        for side in ["left ", "right "] where keys.hasPrefix(side) {
            return side.prefix(1).uppercased() + keys.dropFirst()
        }
        return keys
    }
}

/// Search matches marked in a text, case-insensitively (`Transcripts.highlights`).
enum Highlight {
    static func text(_ text: String, query: String) -> AttributedString {
        var attributed = AttributedString(text)
        for range in Transcripts.highlights(in: text, query: query) {
            guard let lower = AttributedString.Index(range.lowerBound, within: attributed),
                  let upper = AttributedString.Index(range.upperBound, within: attributed) else { continue }
            attributed[lower..<upper].backgroundColor = Color.primary.opacity(0.14)
            attributed[lower..<upper].foregroundColor = Color.primary
        }
        return attributed
    }
}
