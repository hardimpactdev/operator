import SwiftUI

/// Test app for the keyboard (ios/AGENTS.md "Testing the keyboard"): the keyboard's own SwiftUI
/// view and touch handling over a fake text field, so UI tests can type, tap gaps, use the trackpad
/// and take screenshots in the simulator, without a phone.
///
/// Launch arguments: -dark, -compact (a field with autocorrection off: no suggestion bar),
/// -messaging (a Send return key: emojis), -search (a Search return key: no bar), -text <initial text>,
/// -fakeApp (a pretend Operator app answers the keyboard's dictation signals), -recording (with
/// -fakeApp: a dictation runs from the start), -offline (the server check fails), -minimal.
@main
struct HarnessApp: App {
    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("-cursorProbe") { CursorProbeView() } else { HarnessView() }
        }
    }
}

/// A text field as the keyboard sees it through TextTarget.
@MainActor
final class FakeTextTarget: ObservableObject, TextTarget {
    @Published var text: String
    @Published var cursor: Int
    let autocorrectionType: UITextAutocorrectionType
    let autocapitalizationType: UITextAutocapitalizationType = .sentences
    let returnKeyType: UIReturnKeyType
    let keyboardType: UIKeyboardType = .default
    let documentIdentifier: UUID? = UUID()
    var hasText: Bool { !text.isEmpty }

    init(text: String, compact: Bool, messaging: Bool, search: Bool) {
        self.text = text
        cursor = text.count
        autocorrectionType = compact ? .no : .default
        returnKeyType = messaging ? .send : search ? .search : .default
    }

    var documentContextBeforeInput: String? { String(text.prefix(cursor)) }
    var documentContextAfterInput: String? { String(text.dropFirst(cursor)) }

    func insertText(_ inserted: String) {
        let i = text.index(text.startIndex, offsetBy: cursor)
        text.insert(contentsOf: inserted, at: i)
        cursor += inserted.count
    }

    func deleteBackward() {
        guard cursor > 0 else { return }
        let i = text.index(text.startIndex, offsetBy: cursor - 1)
        text.remove(at: i)
        cursor -= 1
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        cursor = max(0, min(text.count, cursor + offset))
    }
}

struct HarnessView: View {
    private static let args = ProcessInfo.processInfo.arguments
    private static func value(after flag: String) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    @StateObject private var field = FakeTextTarget(text: HarnessView.value(after: "-text") ?? "",
                                                    compact: HarnessView.args.contains("-compact"),
                                                    messaging: HarnessView.args.contains("-messaging"),
                                                    search: HarnessView.args.contains("-search"))
    @StateObject private var model: KeyboardModel = {
        // Every test starts in full mode (the choice is remembered between launches).
        Shared.defaults.removeObject(forKey: "keyboard.minimal")
        // And with the first Frequently Used emoji, whatever an earlier test typed.
        Shared.defaults.removeObject(forKey: "keyboard.emoji.recent")
        // The server check: an address nobody answers on (-offline), or none (no check).
        if HarnessView.args.contains("-offline") {
            Shared.defaults.set("127.0.0.1:9", forKey: Shared.Key.serverAddresses)
        } else {
            Shared.defaults.removeObject(forKey: Shared.Key.serverAddresses)
        }
        return KeyboardModel()
    }()
    @State private var fakeApp: FakeOperatorApp?
    @State private var observer: SignalObserver?

    var body: some View {
        let height = KeyboardMetrics.totalHeight(minimal: model.minimal, suggestions: model.wantsSuggestions, emoji: model.emojiOpen,
                                                 search: model.emojiSearching)
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                // The text with | at the cursor, for the tests to read.
                Text(String(field.text.prefix(field.cursor)) + "|" + String(field.text.dropFirst(field.cursor)))
                    .accessibilityIdentifier("output")
                Text(state).font(.caption2).foregroundStyle(.secondary).accessibilityIdentifier("state")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding()
            KeyboardView(model: model)
                .frame(height: height)
                // Stand-in for iOS's keyboard sheet: it starts at the keyboard's top edge, as on the
                // phone when a field is tapped.
                .background(UnevenRoundedRectangle(topLeadingRadius: 30, topTrailingRadius: 30)
                    .fill(Color(white: Self.args.contains("-dark") ? 0.13 : 0.86)))
                .overlay {
                    Color.clear.accessibilityElement().accessibilityIdentifier("keyboardFrame")
                        .accessibilityLabel("keyboard").allowsHitTesting(false)
                }
            // Stand-in for iOS's globe and mic strip below the keyboard.
            Color(white: Self.args.contains("-dark") ? 0.13 : 0.86).frame(height: 74)
        }
        .ignoresSafeArea(edges: .bottom)
        .preferredColorScheme(Self.args.contains("-dark") ? .dark : .light)
        .onAppear {
            model.target = field
            model.fullAccess = true
            model.contextChanged()
            observer = SignalObserver([.changed]) { [model] _ in model.refresh() }
            if Self.args.contains("-fakeApp") {
                let app = FakeOperatorApp(recording: Self.args.contains("-recording"))
                app.phrases = Self.args.contains("-phrases")
                app.spokenOnly = Self.args.contains("-spoken")
                app.missed = Self.args.contains("-missed")
                fakeApp = app
            } else {
                Shared.defaults.set(DictationState.idle.rawValue, forKey: Shared.Key.state)
            }
            if Self.args.contains("-minimal"), !model.minimal { model.toggleMinimal() }
            model.refreshServer()  // as the keyboard does in viewDidAppear
            model.refresh()
        }
    }

    private var state: String {
        "dictation=\(model.state.rawValue) paused=\(model.paused) server=\(model.serverReachable) notice=\(model.notice ?? "-") "
            + "minimal=\(model.minimal) shift=\(model.shift) caps=\(model.capsLock) numbers=\(model.numbers) symbols=\(model.symbols) "
            + "language=\(model.language.rawValue) trackpad=\(model.trackpad) suggestions=\(model.wantsSuggestions) emoji=\(model.emojiOpen) "
            + "strip=\(model.strip.typed ?? "-")|\(model.strip.words.joined(separator: ","))|\(model.strip.emojis.joined()) "
            + "search=\(model.emojiSearching) query=[\(model.emojiQuery)] results=\(model.emojiResults.prefix(3).joined()) catalog=\(EmojiCatalog.count) mem=\(Breadcrumbs.footprint)"
    }
}

/// Stands in for the Operator app: keeps a "session" alive and answers the keyboard's Darwin signals
/// as Dictation.swift does (start, pause, resume, cancel, stop → a result), through the App Group.
@MainActor
final class FakeOperatorApp {
    static let result = "Hallo daar"
    private var observer: SignalObserver?
    private var heartbeat: Timer?
    private var ticker: Timer?
    private var paused = false
    private var elapsed: Double = 0
    private let defaults = Shared.defaults

    /// `phrases`: a live phrase is already transcribed when recording starts, and the stop has
    /// nothing further. `spoken`: the stop carries only the whole transcript, as when the
    /// keyboard never saw a phrase. `missed`: a phrase was counted but never typed.
    var phrases = false
    var spokenOnly = false
    var missed = false
    private var markedMiss = false

    init(recording: Bool) {
        defaults.set(0, forKey: Shared.Key.requestedAt)
        publish(.idle)
        heartbeat = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [defaults] _ in
            defaults.set(Date().timeIntervalSince1970, forKey: Shared.Key.heartbeat)
        }
        defaults.set(Date().timeIntervalSince1970, forKey: Shared.Key.heartbeat)
        observer = SignalObserver([.start, .stop, .cancel, .pause, .resume]) { [weak self] signal in
            self?.handle(signal)
        }
        if recording {
            defaults.set(Date().timeIntervalSince1970, forKey: Shared.Key.requestedAt)  // the keyboard asked
            start()
        }
    }

    private func handle(_ signal: Signal) {
        switch signal {
        case .start: start()
        case .pause, .resume:
            paused = signal == .pause
            defaults.set(paused, forKey: Shared.Key.paused)
            Signal.changed.post()
        case .cancel:
            stopTicker()
            publish(.idle)
        case .stop:
            stopTicker()
            publish(.transcribing)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [self] in
                let tail: String
                let spoken: String
                if spokenOnly || missed {
                    tail = ""
                    spoken = Self.result
                } else if phrases {
                    tail = ""
                    spoken = "Goedemorgen"
                } else {
                    tail = Self.result
                    spoken = ""
                }
                Shared.writeResult(Shared.DictationResult(
                    id: UUID().uuidString, text: tail, spoken: spoken, language: "nl",
                    at: Date().timeIntervalSince1970))
                publish(.idle)
            }
        default: break
        }
    }

    private func start() {
        paused = false
        elapsed = 0
        defaults.set(false, forKey: Shared.Key.paused)
        defaults.set(0, forKey: Shared.Key.elapsed)
        // A new dictation, as the app does: a new epoch, so phrases from the previous one are not
        // typed again. The app group keeps those keys across test launches.
        defaults.set(UUID().uuidString, forKey: Shared.Key.partialEpoch)
        if phrases {
            Shared.writePartials([Shared.Partial(seq: 1, text: "Goedemorgen", language: "nl")])
        } else {
            Shared.writePartials([])
        }
        publish(.recording)
        ticker = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        if !paused { elapsed += 0.04 }
        // After the keyboard has adopted this dictation's epoch: the phrase is counted, and the
        // field never received it.
        if missed, !markedMiss, elapsed > 0.3 {
            markedMiss = true
            defaults.set(1, forKey: "keyboard.insertedPartialSeq")
            Shared.writePartials([Shared.Partial(seq: 1, text: "Goedemorgen", language: "nl")])
        }
        defaults.set(paused ? 0 : Float.random(in: 0.02...0.12), forKey: Shared.Key.level)
        defaults.set(elapsed, forKey: Shared.Key.elapsed)
        Signal.changed.post()
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
        paused = false
        defaults.set(false, forKey: Shared.Key.paused)
    }

    private func publish(_ state: DictationState) {
        defaults.set(state.rawValue, forKey: Shared.Key.state)
        Signal.changed.post()
    }
}
