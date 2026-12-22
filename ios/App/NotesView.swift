import SwiftUI
import DesignKit
import UIKit

/// Present above the current destination, including the Settings sheet. The old list-header
/// message disappeared behind an editor or sheet during a keyboard handoff.
private struct KeyboardReturnNotice: ViewModifier {
    @Environment(Dictation.self) private var dictation
    var enabled = true

    func body(content: Content) -> some View {
        content.alert("Return to your app", isPresented: Binding(
            get: { enabled && dictation.returnPrompt != nil },
            set: { if !$0 && enabled { dictation.dismissReturnPrompt() } }
        )) {
            Button("OK") { dictation.dismissReturnPrompt() }
        } message: {
            Text(dictation.returnPrompt ?? "")
        }
    }
}

struct NotesView: View {
    @Environment(\.kitTheme) private var theme
    @Environment(NotesStore.self) private var notes
    @Environment(Dictation.self) private var dictation
    @Environment(\.colorScheme) private var scheme
    @State private var search = ""
    @State private var searching = false
    @State private var showSettings = false
    @State private var notice: String?
    @State private var noticeID = UUID()
    @State private var pinnedDay: String?
    @AppStorage("server.address") private var serverAddress = ""
    private var serverToken: String { ServerCredential.shared.token }

    private var needsServer: Bool {
        serverToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || ServerCheck.bases(serverAddress).isEmpty || notes.requiresSignIn
    }
    private var showsSetup: Bool { notes.notes.isEmpty && needsServer && !searching }
    @State private var topEdge = NotesTopEdge()
    /// `-keyboardCheck` (simulator screenshots): a focused text field, so the keyboard shows.
    @State private var checkText = ""
    @FocusState private var checkFocused: Bool
    @FocusState private var searchFocused: Bool
    private let keyboardCheck = ProcessInfo.processInfo.arguments.contains("-keyboardCheck")

    private var shown: [Note] {
        search.isEmpty ? notes.notes : notes.notes.filter { $0.text.localizedCaseInsensitiveContains(search) }
    }

    private var groups: [DayGroup] {
        let calendar = Calendar.current
        var order: [String] = []
        var buckets: [String: [Note]] = [:]
        for note in shown {
            let title = Self.dayTitle(note.created, calendar: calendar)
            if buckets[title] == nil { order.append(title) }
            buckets[title, default: []].append(note)
        }
        return order.map { DayGroup(title: $0, notes: buckets[$0] ?? []) }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                noteList(minimumHeight: geometry.size.height)
                    .scrollClipDisabled()
                    .onPreferenceChange(DayMarksKey.self) { marks in
                        if let day = marks.last(where: { $0.minY <= 1 })?.title ?? marks.first?.title {
                            pinnedDay = day
                        }
                    }
                    .kitGlassScroll {
                        if !showsSetup { topBar }
                    } bottomBar: {
                        if !showSettings {
                            VStack(spacing: 12) {
                                if let notice { bottomNotice(notice) }
                                if !showsSetup { footer }
                            }
                            .animation(.easeOut(duration: 0.2), value: noticeID)
                        }
                    }
                    .background(OperatorColor.background)
                    .toolbar(.hidden, for: .navigationBar)
                    .navigationDestination(for: UUID.self) { id in NoteEditor(id: id) }
                    .sheet(isPresented: $showSettings) {
                        SettingsView().modifier(KeyboardReturnNotice())
                    }
            }
        }
        .modifier(KeyboardReturnNotice(enabled: !showSettings))
        .onChange(of: dictation.errorID) { _, _ in
            if let error = dictation.lastError { showNotice(error) }
        }
        .onChange(of: notes.syncError) { _, error in
            if error != nil, !notes.requiresSignIn, !needsServer {
                showNotice("Couldn’t connect to your server. Your notes are saved on this iPhone.")
            }
        }
        .onChange(of: search) { _, _ in pinnedDay = nil }
        .task(id: noticeID) {
            guard notice != nil else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            withAnimation(.easeOut(duration: 0.2)) { notice = nil }
        }
    }

    private func showNotice(_ message: String) {
        withAnimation(.easeOut(duration: 0.2)) {
            notice = message
            noticeID = UUID()
        }
    }

    private func connect() {
        showSettings = true
    }

    private func bottomNotice(_ message: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: needsServer ? "server.rack" : "exclamationmark.bubble")
            Text(message)
                .font(.system(size: 14))
                .frame(maxWidth: .infinity, alignment: .leading)
            if needsServer {
                Button("Connect", action: connect)
                    .font(.system(size: 14, weight: .semibold))
            }
            Button {
                withAnimation { notice = nil }
            } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
            }
            .accessibilityLabel("Dismiss notice")
        }
        .foregroundStyle(OperatorColor.text)
        .padding(16)
        .background(OperatorColor.fill, in: RoundedRectangle(cornerRadius: 20))
        .padding(.horizontal, 16)
        .accessibilityIdentifier("noteNotice")
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// The current day sits opposite Notes on the clear bar. Settings and search live in the footer.
    private var topBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center) {
                Text("Notes")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(OperatorColor.text)
                Spacer(minLength: 8)
                if let day = groups.first(where: { $0.title == pinnedDay })?.title ?? groups.first?.title {
                    PinnedDayHeader(title: day, edge: topEdge)
                        .frame(width: 150, height: 20)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 24)
    }

    private var recording: Bool { dictation.state == .recording || dictation.state == .transcribing }

    /// Idle is settings, dictate, and search. Search replaces that row with a field that sits above the keyboard.
    @ViewBuilder private var footer: some View {
        // Keyboard dictation belongs to this field. Removing it resigns first responder
        // and dismisses the keyboard as soon as its recording controls appear.
        if searching {
            searchField
        } else {
            NoteFooter(showsChrome: true, onSettings: { showSettings = true }, onSearch: {
                searching = true
                searchFocused = true
            })
        }
    }

    /// A keyboard-colored sheet. The field uses the page color. The fill continues under the keyboard,
    /// so the keyboard reads as sitting on the same sheet.
    private var searchField: some View {
        let sheet = scheme == .dark
            ? Color(red: 24 / 255, green: 24 / 255, blue: 26 / 255)
            : Color(red: 212 / 255, green: 214 / 255, blue: 220 / 255)
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(OperatorColor.tertiary)
            TextField("Search", text: $search)
                .focused($searchFocused)
                .font(.system(size: 16))
                .foregroundStyle(OperatorColor.text)
                .textFieldStyle(.plain)
                .submitLabel(.search)
            Button {
                search = ""
                searching = false
                searchFocused = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(theme.onAccent)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(theme.accent))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel search")
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(maxWidth: .infinity)
        .frame(height: 40)
        .background(OperatorColor.background, in: Capsule())
        .padding(.horizontal, 10)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .background {
            // Same 30 pt top radius as the keyboard sheet. No bottom radius: the sheet runs to the
            // screen edge and iOS's screen mask rounds the bottom.
            UnevenRoundedRectangle(topLeadingRadius: 30, bottomLeadingRadius: 0, bottomTrailingRadius: 0, topTrailingRadius: 30, style: .continuous)
                .fill(sheet)
                .ignoresSafeArea(edges: [.horizontal, .bottom])
        }
        .onAppear { searchFocused = true }
    }

    private func noteList(minimumHeight: CGFloat) -> some View {
        KitScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                if keyboardCheck {
                    TextField("Type here", text: $checkText, axis: .vertical)
                        .focused($checkFocused)
                        .padding(.horizontal, 20)
                        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { checkFocused = true } }
                    Button("Hide keyboard") { checkFocused = false }
                        .accessibilityIdentifier("hideKeyboard")
                        .padding(.horizontal, 20)
                }
                if dictation.sessionActive {
                    KeyboardSessionRow()
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                }
                if shown.isEmpty {
                    empty
                }
                ForEach(groups) { group in
                    Section {
                        ForEach(group.notes) { note in
                            SwipeRow { notes.delete(note.id) } content: {
                                NavigationLink(value: note.id) {
                                    NoteRow(note: note, pending: notes.isPending(note.id), recording: isRecording(note.id))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } header: {
                        GeometryReader { marker in
                            Color.clear.preference(key: DayMarksKey.self, value: [
                                DayMark(title: group.title, minY: marker.frame(in: .named("notesViewport")).minY)
                            ])
                        }
                        .frame(height: 21)
                    }
                }
            }
            .frame(minHeight: showsSetup ? minimumHeight : 0)
            .background(NotesScrollViewConnection(edge: topEdge))
        }
        .refreshable {
            await notes.sync()
            if let error = notes.syncError {
                showNotice(notes.requiresSignIn ? error : "Couldn’t connect to your server. Your notes are saved on this iPhone.")
            }
        }
        .coordinateSpace(name: "notesViewport")
    }

    private func isRecording(_ id: UUID) -> Bool {
        dictation.liveNoteID == id && (dictation.state == .recording || dictation.state == .transcribing)
    }

    @ViewBuilder private var empty: some View {
        if showsSetup {
            VStack(spacing: 18) {
                Image("OperatorMark")
                    .renderingMode(.template)
                    .resizable()
                    .frame(width: 72, height: 72)
                    .foregroundStyle(OperatorColor.text)
                    .frame(width: 88, height: 88)
                    .background(OperatorColor.fill, in: RoundedRectangle(cornerRadius: 28))
                Text("Your words, written down.")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(OperatorColor.text)
                Text("Connect to an Operator server to start dictating.\nYour notes are saved on this iPhone.")
                    .font(.system(size: 16))
                    .foregroundStyle(OperatorColor.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(4)
                Button("Connect", action: connect)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.onAccent)
                    .padding(.horizontal, 28)
                    .frame(height: 52)
                    .background(theme.accent, in: Capsule())
                    .padding(.top, 10)
                    .accessibilityIdentifier("connectToOperator")
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .multilineTextAlignment(.center)
        } else {
        VStack(spacing: 6) {
            Image(systemName: "waveform")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(OperatorColor.secondary)
                .frame(width: 48, height: 48)
                .background(OperatorColor.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            Text(search.isEmpty ? "No notes yet" : "No notes match “\(search)”")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(OperatorColor.text)
                .padding(.top, 6)
            if search.isEmpty {
                Text("Tap the Operator button and speak. Operator writes it down.")
                    .font(.system(size: 12))
                    .foregroundStyle(OperatorColor.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 72)
        .padding(.horizontal, 16)
        }
    }

    private static func dayTitle(_ date: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }
}

private struct DayGroup: Identifiable {
    var id: String { title }
    var title: String
    var notes: [Note]
}

struct NoteRow: View {
    @Environment(Dictation.self) private var dictation
    let note: Note
    let pending: Bool
    var recording: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 15, weight: recording ? .semibold : .regular))
                .foregroundStyle(OperatorColor.text)
                .lineLimit(4)
                .multilineTextAlignment(.leading)
                .overlay(alignment: .topLeading) {
                    if recording {
                        Circle()
                            .fill(OperatorColor.recording)
                            .frame(width: 7, height: 7)
                            // Keep the text at the common 20 pt inset. The dot sits
                            // halfway across that gutter, beside the first line.
                            .frame(width: 20, height: UIFont.systemFont(ofSize: 15, weight: .semibold).lineHeight)
                            .offset(x: -20)
                            .accessibilityLabel("Recording")
                    }
                }
            HStack(spacing: 6) {
                if recording {
                    Text(clock(dictation.elapsed))
                } else {
                    Text(note.created, format: .dateTime.hour().minute())
                }
                if pending {
                    Image(systemName: "arrow.triangle.2.circlepath").accessibilityLabel("Not synced yet")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(recording ? OperatorColor.secondary : OperatorColor.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
        .padding(.horizontal, 20)
        .contentShape(Rectangle())
    }

    private var title: String {
        if recording, note.text.isEmpty { return "Listening…" }
        return note.text.isEmpty ? "Empty note" : note.text
    }

    private func clock(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds))
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }
}

private struct DayMark: Equatable {
    var title: String
    var minY: CGFloat
}

private struct DayMarksKey: PreferenceKey {
    static var defaultValue: [DayMark] = []
    static func reduce(value: inout [DayMark], nextValue: () -> [DayMark]) {
        value.append(contentsOf: nextValue())
    }
}

/// Keep the day label connected to the scroll view's native top edge effect.
@MainActor private final class NotesTopEdge {
    weak var scrollView: UIScrollView? { didSet { connect() } }
    weak var header: PinnedDayHeaderView? { didSet { connect() } }

    private func connect() {
        header?.edgeInteraction.scrollView = scrollView
    }
}

private struct NotesScrollViewConnection: UIViewRepresentable {
    let edge: NotesTopEdge

    func makeUIView(context: Context) -> NotesScrollViewConnectionView {
        NotesScrollViewConnectionView(edge: edge)
    }

    func updateUIView(_ view: NotesScrollViewConnectionView, context: Context) {
        view.connect()
    }
}

private final class NotesScrollViewConnectionView: UIView {
    private let edge: NotesTopEdge

    init(edge: NotesTopEdge) {
        self.edge = edge
        super.init(frame: .zero)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        connect()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        connect()
    }

    func connect() {
        var ancestor = superview
        while let view = ancestor {
            if let scrollView = view as? UIScrollView {
                if edge.scrollView !== scrollView { edge.scrollView = scrollView }
                return
            }
            ancestor = view.superview
        }
    }
}

private struct PinnedDayHeader: UIViewRepresentable {
    let title: String
    let edge: NotesTopEdge

    func makeUIView(context: Context) -> PinnedDayHeaderView {
        let view = PinnedDayHeaderView()
        edge.header = view
        return view
    }

    func updateUIView(_ view: PinnedDayHeaderView, context: Context) {
        view.label.attributedText = NSAttributedString(string: title.uppercased(), attributes: [.kern: 1])
        view.label.textColor = UIColor(OperatorColor.secondary)
        view.label.accessibilityLabel = title
    }
}

private final class PinnedDayHeaderView: UIView {
    let label = UILabel()
    let edgeInteraction = UIScrollEdgeElementContainerInteraction()

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        label.font = .systemFont(ofSize: 11, weight: .semibold)
        label.textAlignment = .right
        label.isAccessibilityElement = true
        addSubview(label)
        edgeInteraction.edge = .top
        addInteraction(edgeInteraction)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds
    }
}

/// A horizontal swipe reveals Delete. The row stays in the scroll view, so the day headers can pin.
private struct SwipeRow<Content: View>: View {
    var onDelete: () -> Void
    @ViewBuilder var content: () -> Content
    @State private var offset: CGFloat = 0

    var body: some View {
        content()
                .background(OperatorColor.background)
                .offset(x: offset)
                .highPriorityGesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { value in
                            guard abs(value.translation.width) > abs(value.translation.height) else { return }
                            offset = min(0, value.translation.width)
                        }
                        .onEnded { value in
                            withAnimation(.smooth(duration: 0.2)) {
                                offset = value.translation.width < -48 ? -76 : 0
                            }
                        }
                )
                .background(alignment: .trailing) {
                    // A closed row has no red layer to flash through while the app's
                    // snapshot or scroll-edge blur settles during a keyboard handoff.
                    if offset < 0 {
                        Button(role: .destructive, action: onDelete) {
                            Image(systemName: "trash")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: -offset)
                                .frame(maxHeight: .infinity)
                                .background(OperatorColor.recording)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete")
                    }
                }
        .clipped()
    }
}

struct KeyboardSessionRow: View {
    @Environment(Dictation.self) private var dictation

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(dictation.purpose == .keyboard && dictation.state == .recording ? "Recording for the keyboard" : "Keyboard session on")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(OperatorColor.text)
                Text(dictation.purpose == .keyboard ? "Go back to your app (swipe right on the bottom edge) and stop it there."
                     : "The Operator keyboard dictates without opening this app.")
                    .font(.system(size: 12))
                    .foregroundStyle(OperatorColor.secondary)
            }
            Spacer()
            Button("End") { dictation.endSession() }
                .buttonStyle(.bordered)
        }
    }
}

/// Glass footer. On the notes screen the idle row is a settings circle, the dictate button, and a
/// search circle. Recording replaces that row with Cancel, the duration key, the waveform, and Stop.
struct NoteFooter: View {
    var showsChrome = false
    var onSettings: () -> Void = {}
    var onSearch: () -> Void = {}
    @Environment(Dictation.self) private var dictation
    @Environment(\.colorScheme) private var scheme
    @Namespace private var glass

    /// The glass row follows `footerLive`, which the tap sets before any capture work.
    private var live: Bool { dictation.footerLive }
    private var writing: Bool { dictation.state == .transcribing }
    private let controlHeight: CGFloat = 44
    private let rowGap: CGFloat = 8
    /// Same inset the cancel glyph has inside its circle. The mic key uses it on the left and right.
    private var inset: CGFloat { (controlHeight - 15) / 2 }
    /// Fixed, so the stop key matches it on the first frame. Measuring mid-transition
    /// restarted the glass morph and dropped it off the 120 Hz cadence.
    private let micWidth: CGFloat = 64

    var body: some View {
        GlassEffectContainer(spacing: rowGap) {
            HStack(spacing: rowGap) {
                if live {
                    glassControl(id: "cancel", label: "Cancel", action: dictation.cancelRecording, width: controlHeight, shape: Circle()) {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    glassControl(id: "pause",
                                 label: dictation.paused ? "Resume microphone" : "Pause microphone",
                                 action: dictation.togglePause,
                                 shape: Capsule()) {
                        VStack(spacing: 2) {
                            Image(systemName: dictation.paused ? "mic.slash.fill" : "mic.fill")
                                .font(.system(size: 13, weight: .medium))
                            RecordingClock(writing: writing)
                        }
                        .padding(.horizontal, inset)
                    }
                    RecordingWave(inset: inset, tint: idleTint, glass: glass)
                    glassControl(id: "stop", label: "Stop", action: dictation.toggleNote,
                                 width: controlHeight + rowGap + micWidth, shape: Capsule(), tint: stopTint) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(Color.white)
                            .frame(width: 12, height: 12)
                    }
                } else {
                    idle
                }
            }
            .disabled(writing || (dictation.state == .recording && !live))
        }
        .padding(.horizontal, 16)
        .padding(.top, 28)
        .padding(.bottom, 8)
        .fixedSize(horizontal: false, vertical: true)
        .animation(.snappy(duration: 0.32), value: live)
    }

    /// Dark wash, light enough that the liquid-glass highlight still shows.
    private var idleTint: Color {
        scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.78)
    }

    private var stopTint: Color {
        scheme == .dark ? Color(red: 1, green: 69 / 255, blue: 58 / 255) : Color(red: 1, green: 59 / 255, blue: 48 / 255)
    }

    private var idle: some View {
        HStack(spacing: rowGap) {
            if showsChrome {
                glassControl(id: "settings", label: "Settings", action: onSettings, width: controlHeight, shape: Circle()) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 17, weight: .medium))
                }
            }
            Button { dictation.toggleNote() } label: {
                Image("OperatorMark")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 23, height: 23)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: controlHeight)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(idleTint).interactive(), in: .capsule)
            .glassEffectID("hub", in: glass)
            .accessibilityLabel("Record a note")
            if showsChrome {
                glassControl(id: "search", label: "Search", action: onSearch, width: controlHeight, shape: Circle()) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 17, weight: .medium))
                }
            }
        }
    }

    private func glassControl<Label: View, S: InsettableShape>(id: String, label: String, action: @escaping () -> Void, width: CGFloat? = nil, shape: S, tint: Color? = nil, @ViewBuilder content: () -> Label) -> some View {
        Button(action: action) {
            content()
                .foregroundStyle(.white)
                .frame(width: width, height: controlHeight)
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(tint ?? idleTint).interactive(), in: shape)
        .glassEffectID(id, in: glass)
        .glassEffectTransition(.matchedGeometry)
        .accessibilityLabel(label)
    }

}

/// The running clock. Its own view, so a tick does not rebuild the glass row.
private struct RecordingClock: View {
    var writing: Bool
    @Environment(Dictation.self) private var dictation

    var body: some View {
        Text(writing ? "…" : clock(dictation.elapsed))
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .lineLimit(1)
    }

    private func clock(_ seconds: TimeInterval) -> String {
        let whole = max(0, Int(seconds))
        return "\(whole / 60):" + String(format: "%02d", whole % 60)
    }
}

/// The waveform capsule. The glass plate does not read the bands, so the bars
/// can move at the display rate without redrawing the liquid glass.
private struct RecordingWave: View {
    var inset: CGFloat
    var tint: Color
    var glass: Namespace.ID
    @Environment(Dictation.self) private var dictation

    var body: some View {
        VoiceLines(dictation: dictation, color: .white)
            .padding(.horizontal, inset)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .glassEffect(.regular.tint(tint).interactive(), in: .capsule)
            .glassEffectID("hub", in: glass)
    }
}

private struct VoiceLines: View {
    var dictation: Dictation
    var color: Color

    var body: some View {
        VoiceWaveform(color: color) { [weak dictation] in
            let phase: VoiceMotion.Phase = dictation?.state == .recording
                ? (dictation?.paused == true ? .paused : .recording) : .processing
            return .init(level: dictation?.level ?? 0, phase: phase)
        }
    }
}

struct NoteEditor: View {
    let id: UUID
    @Environment(NotesStore.self) private var notes
    @Environment(Dictation.self) private var dictation
    @State private var draft = NoteDraft()

    /// Keep following a note recorded from home while its transcript arrives.
    private var follow: Bool {
        dictation.liveNoteID == id && (dictation.state == .recording || dictation.state == .transcribing)
    }

    private var stored: String { notes.notes.first { $0.id == id }?.text ?? "" }

    var body: some View {
        TextEditor(text: Binding(get: { draft.text }, set: { draft.type($0, live: follow) }))
            // The live text owns the note while it is recorded and transcribed: read only.
            .disabled(follow)
            .font(.system(size: 16))
            .foregroundStyle(OperatorColor.text)
            .scrollContentBackground(.hidden)
            .padding(.horizontal)
            .scrollClipDisabled()
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .background {
                // Paint behind the keyboard's transparent rounded corners as well.
                // Only the background ignores the keyboard; text still moves above it.
                OperatorColor.background.ignoresSafeArea()
            }
            .navigationTitle(notes.notes.first { $0.id == id }.map { $0.created.formatted(date: .abbreviated, time: .shortened) } ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ShareLink(item: draft.text)
            }
            .onAppear { draft = NoteDraft(stored) }
            .onChange(of: stored) { _, new in draft.stored(new) }
            .onDisappear { if let text = draft.save() { notes.update(id, text: text) } }
    }
}
