import SwiftUI
import UIKit

/// Operator's keyboard (design: ../design/DESIGN.md). The app records (Shared.swift); this extension
/// types, suggests words (Suggestions.swift), starts and stops dictations and types their text.
final class KeyboardViewController: UIInputViewController {
    let model = KeyboardModel()
    private let connectionID = String(UUID().uuidString.prefix(8))
    private var keyConnectionProbes = 0

    /// Observation only: never infer failure or retry from the bounded context mirror.
    func probeInsertion(_ text: String, action: String) {
        guard Breadcrumbs.enabled else { return }
        guard action == "dictation" || keyConnectionProbes < 4 else { return }
        if action == "key" { keyConnectionProbes += 1 }
        noteConnection("before-\(action)", expected: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.noteConnection("after-\(action)", expected: text)
        }
    }

    private func noteConnection(_ event: String, expected: String?) {
        guard Breadcrumbs.enabled else { return }
        let exception = OperatorTry {
            let proxy = self.textDocumentProxy
            let before = proxy.documentContextBeforeInput
            let after = proxy.documentContextAfterInput
            let suffix = expected.map { before?.hasSuffix($0) == true } ?? false
            Breadcrumbs.note("connection \(self.connectionID) pid \(ProcessInfo.processInfo.processIdentifier) \(event) attached \(self.viewIfLoaded?.window != nil) appeared \(self.acceptsDictationResults) document \(OperatorDocumentIdentifier(proxy) ?? "none") before \(before?.count ?? -1) after \(after?.count ?? -1) selected \(proxy.selectedText?.count ?? -1) hasText \(proxy.hasText) expectedChars \(expected?.count ?? 0) suffixVisible \(suffix)")
        }
        if let exception {
            Breadcrumbs.note("connection \(connectionID) \(event) exception \(exception.name.rawValue)")
        }
    }

    /// A retained controller still has a proxy while its host field is disconnected.
    /// Only the appeared keyboard may consume shared dictation results.
    private(set) var acceptsDictationResults = false
    /// UIKit can present another host's controller without disappearing the previous one.
    /// All instances in this extension process share results; only the latest may consume them.
    private static weak var resultConsumer: KeyboardViewController?
    private var observer: SignalObserver?
    private var host: UIHostingController<KeyboardView>?
    private var heightConstraint: NSLayoutConstraint?

    /// The keyboard's height by the design (the sheet edge at its top).
    private var designHeight: CGFloat {
        let recording = model.state == .recording || model.state == .transcribing
        return KeyboardMetrics.totalHeight(minimal: model.minimal, suggestions: model.wantsSuggestions,
                                           emoji: model.emojiOpen && !recording, search: model.emojiSearching)
    }

    /// iOS's 17 pt band (FB24460699): after a globe switch from Apple's keyboard iOS keeps a 17 pt
    /// inset above a third-party keyboard, invisible from inside it. The only sign (measured on
    /// The maintainer's phone): a fresh keyboard is first laid out at iOS's default height (224)
    /// and then at ours; with the band it starts at a remembered height. Then the keyboard drops
    /// 17 pt of its own top room, so the keys and words sit where they do without the band.
    static let iosBand: CGFloat = 17
    /// The band cannot be told apart from inside the keyboard (identical logs with and without it),
    /// so the guess fails in some apps. It stays on (after trying both).
    private var layoutHeights: [CGFloat] = []
    private var appearedAt = Date()
    static let iosDefaultHeight: CGFloat = 224
    private var bandChecked = false

    private func checkForIOSBand() {
        guard !bandChecked, let screen = view.window?.screen, view.bounds.height < screen.bounds.height - 1 else { return }
        bandChecked = true
        // iOS's default first height: a fresh presentation, no band. Any other first height is a
        // remembered one (ours, or ours minus the band: 243.7 = 260.7 - 17 in Safari after an app
        // switch), and then the band was there in every screenshot.
        let band = abs(view.bounds.height - Self.iosDefaultHeight) < 1.5 ? 0 : Self.iosBand
        Breadcrumbs.note(String(format: "first layout h%.1f, design %.1f: iOS band %.0f", view.bounds.height, designHeight, band))
        if band != model.sheetMargin {
            model.sheetMargin = band
            updateHeight()
        }
    }

    /// The bar's room only in fields that want suggestions (Apple hides it, and shortens the
    /// keyboard, when a field switches autocorrection off).
    func updateHeight() {
        let height = designHeight - model.topCut
        if heightConstraint?.constant != height { heightConstraint?.constant = height }
    }


    override init(nibName: String?, bundle: Bundle?) {
        Breadcrumbs.start()
        super.init(nibName: nibName, bundle: bundle)
    }

    required init?(coder: NSCoder) {
        Breadcrumbs.start()
        super.init(coder: coder)
    }

    /// When the view loaded and the keyboard last began to appear (CACurrentMediaTime), for the
    /// open-time log: how long until the first complete layout (the keyboard's own size, keys on).
    private var loadedAt: CFTimeInterval = 0
    private var willAppearAt: CFTimeInterval = 0
    private var completeLayoutLogged = false

    override func viewDidLoad() {
        loadedAt = CACurrentMediaTime()
        super.viewDidLoad()
        Breadcrumbs.note("viewDidLoad, keyboard \(String(describing: textInputMode?.primaryLanguage))")
        model.controller = self
        view.backgroundColor = .clear
        // The height constraint from the start, and viewWillAppear sets the field's height before
        // iOS presents the keyboard: a height that changes after presentation (as with Dictus's late
        // constraint, tried 2026-10-04) leaves iOS's sheet taller than the keyboard.
        let height = view.heightAnchor.constraint(equalToConstant: KeyboardMetrics.height)
        // Required: after presentation iOS pins the height with its own constraint (1000), and a 999 one
        // lost to it, so minimal mode kept the full height (phone test, 2026-10-04).
        height.priority = .required
        height.isActive = true
        heightConstraint = height
        observer = SignalObserver([.changed, .meter, .keyboardSetupCheck]) { [weak self] signal in
            guard let self else { return }
            if signal == .keyboardSetupCheck {
                if self.host != nil, self.view.window != nil { self.reportSetup() }
            } else if signal == .meter {
                self.model.refreshMeter()
            } else {
                self.model.refresh()
            }
        }
        Breadcrumbs.note("viewDidLoad done")
    }

    /// The SwiftUI keyboard exists only while it is on screen: iOS keeps a hidden keyboard's view
    /// alive after the controller is gone, and with it the whole SwiftUI tree and the model (about
    /// 8 MB per appearance), so it is built in viewWillAppear and removed in viewDidDisappear.
    private func showKeyboardView() {
        guard host == nil else { return }
        let host = UIHostingController(rootView: KeyboardView(model: model))
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        self.host = host
    }

    private func removeKeyboardView() {
        guard let host else { return }
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
        self.host = nil
    }

    /// Report to the containing app without relying on App Group access, which is unavailable
    /// until Full Access is enabled. These notifications carry no text or other user data.
    private func reportSetup() {
        Signal.keyboardSetupPresent.post()
        (hasFullAccess ? Signal.keyboardSetupGranted : Signal.keyboardSetupDenied).post()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        willAppearAt = CACurrentMediaTime()
        completeLayoutLogged = false
        eventsLogged = 0
        layoutsLogged = 0
        bandChecked = false
        layoutHeights = []
        appearedAt = Date()
        Breadcrumbs.note("viewWillAppear, full access \(hasFullAccess), view h\(view.bounds.height), window h\(view.window?.bounds.height ?? -1)")
        showKeyboardView()
        HostAppResolver.keyboardWillAppear()
        model.fullAccess = hasFullAccess
        reportSetup()
        // The height before the keyboard shows: iOS adds its margin above the keyboard only when it
        // first presents it, so changing the height afterwards (fields without suggestions) left
        // too little room at the top until the keyboard was shown again. Only the field's
        // field's settings are read here, guarded: an early proxy read can raise in UIKit.
        var wants = true
        if let exception = OperatorTry({ wants = KeyboardModel.wantsSuggestions(ProxyTarget(self.textDocumentProxy)) }) {
            Breadcrumbs.note("early autocorrection read failed: \(exception.name.rawValue)")
        }
        model.setWantsSuggestions(wants)
        model.sheetMargin = 0  // checkForIOSBand decides again for this appearance
        updateHeight()
        // Not the text proxy yet: in some apps iOS has not connected the keyboard to the text field
        // here, and reading documentContextBeforeInput crashed inside UIKit
        // (-[__NSArrayM setNeedsInputModeSwitchKey:]). viewDidAppear reads it.
        Breadcrumbs.note("viewWillAppear done")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Breadcrumbs.note("viewDidAppear \(view.bounds.size)")
        model.refreshServer()

        if Breadcrumbs.enabled { logAppearance() }
        if let host = HostAppResolver.currentHost(for: self) {
            model.host = host
            model.messaging = EmojiSuggestions.messagingApps.contains(host)
            Breadcrumbs.note("host \(host), messaging \(model.messaging)")
        }
        Breadcrumbs.watchMemory()
        if let previous = Self.resultConsumer, previous !== self {
            previous.acceptsDictationResults = false
            previous.model.suspendResultWatch()
            Breadcrumbs.note("result consumer revoked \(previous.connectionID)")
        }
        Self.resultConsumer = self
        Breadcrumbs.note("result consumer active \(connectionID)")
        acceptsDictationResults = true
        keyConnectionProbes = 0
        noteConnection("appeared", expected: nil)
        model.refresh()  // a result that arrived while the keyboard was gone (it is inserted once)
        model.contextChanged()
        updateHeight()
    }

    private func logAppearance() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            var traits = "?"
            _ = OperatorTry({
                let p = self.textDocumentProxy
                traits = "kb \(p.keyboardType?.rawValue ?? -1) ret \(p.returnKeyType?.rawValue ?? -1) ac \(p.autocorrectionType?.rawValue ?? -1) cap \(p.autocapitalizationType?.rawValue ?? -1) sc \(p.spellCheckingType?.rawValue ?? -1) tc \(p.textContentType?.rawValue ?? "-") smart \(p.smartQuotesType?.rawValue ?? -1) secure \(p.isSecureTextEntry ?? false) before \((p.documentContextBeforeInput ?? "").count) after \((p.documentContextAfterInput ?? "").count)"
            })
            Breadcrumbs.note(String(format: "APPEARANCE host %@ minimal %@ suggestions %@ heights %@ switchKey %@ dictKey %@ %@",
                                    HostAppResolver.currentHost(for: self) ?? "-", self.model.minimal ? "y" : "n", self.model.wantsSuggestions ? "y" : "n",
                                    self.layoutHeights.map { String(format: "%.1f", $0) }.joined(separator: ">"),
                                    self.needsInputModeSwitchKey ? "y" : "n", self.hasDictationKey ? "y" : "n", traits))
        }

        // Settled values, to compare apps where iOS's sheet sits higher than the keyboard.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, let window = self.view.window else { return }
            let onScreen = self.view.convert(self.view.bounds, to: window.screen.coordinateSpace)
            Breadcrumbs.note(String(format: "settled: view h%.1f, window h%.1f, view top on screen %.1f, screen h%.1f, constraint %.1f",
                                    self.view.bounds.height, window.bounds.height, onScreen.minY, window.screen.bounds.height,
                                    self.heightConstraint?.constant ?? -1))
        }
        measureSheetMargin()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        Breadcrumbs.note("viewWillDisappear")
        Breadcrumbs.note("connection \(connectionID) disappearing")
        acceptsDictationResults = false
        if Self.resultConsumer === self { Self.resultConsumer = nil }
        model.suspendResultWatch()
        Breadcrumbs.stopWatchingMemory()
    }

    /// Where iOS's sheet edge is relative to our view, so the suggestion words can sit centred
    /// between it and the keys in every app. The keyboard's container is the nearest ancestor that
    /// starts above our view by less than 40 pt; the chain is logged to check this per app.
    private var layoutsLogged = 0
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let now = CACurrentMediaTime()
        if Breadcrumbs.enabled, layoutsLogged < 8 {
            layoutsLogged += 1
            Breadcrumbs.note(String(format: "layout w%.1f h%.1f window h%.1f, %.1f ms after load, %.1f ms after willAppear",
                                    view.bounds.width, view.bounds.height, view.window?.bounds.height ?? -1,
                                    (now - loadedAt) * 1000, (now - willAppearAt) * 1000))
        }
        if Breadcrumbs.enabled, !completeLayoutLogged, host != nil, let window = view.window, view.bounds.width == window.bounds.width,
           let constant = heightConstraint?.constant, abs(view.bounds.height - constant) < 0.5 {
            completeLayoutLogged = true
            Breadcrumbs.note(String(format: "OPENTIME first complete layout w%.1f h%.1f: %.1f ms after load, %.1f ms after willAppear",
                                    view.bounds.width, view.bounds.height, (now - loadedAt) * 1000, (now - willAppearAt) * 1000))
        }
        if layoutHeights.last != view.bounds.height, layoutHeights.count < 12 {
            layoutHeights.append(view.bounds.height)
        }
        checkForIOSBand()
    }

    private func measureSheetMargin() {
        var chain: [String] = []
        var margin: CGFloat?
        var ancestor = view.superview
        while let current = ancestor, chain.count < 6 {
            let top = view.convert(CGPoint.zero, to: current).y
            chain.append("\(type(of: current)) h\(Int(current.bounds.height)) top\(String(format: "%.1f", top))")
            if margin == nil, top > 0.5, top < 40 { margin = top }
            ancestor = current.superview
        }
        Breadcrumbs.note("height \(view.bounds.height), sheet margin \(margin.map { String(format: "%.1f", $0) } ?? "none"): \(chain.joined(separator: " < "))")
        _ = margin
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        removeKeyboardView()
    }

    deinit {
        Breadcrumbs.note("controller freed")
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        Breadcrumbs.note("memory warning")
    }

    /// Events in order after each appearance (a few), to tell a fresh field from a globe switch.
    private var eventsLogged = 0
    private func noteEvent(_ name: String) {
        guard eventsLogged < 6 else { return }
        eventsLogged += 1
        Breadcrumbs.note("event \(name)")
    }

    override func textWillChange(_ textInput: UITextInput?) {
        noteEvent("textWillChange")
        super.textWillChange(textInput)
    }

    override func selectionWillChange(_ textInput: UITextInput?) {
        noteEvent("selectionWillChange")
        super.selectionWillChange(textInput)
    }

    override func textDidChange(_ textInput: UITextInput?) {
        noteEvent("textDidChange")
        model.contextChanged()
        updateHeight()
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        noteEvent("selectionDidChange")
        model.contextChanged()
    }

    /// The app's URL, naming the app we type in (`host`), so Operator can start the microphone and
    /// send you straight back. `extensionContext.open` is the documented way; keyboards are often
    /// refused it, so the responder chain's application object is tried next.
    func openApp() {
        HostAppResolver.harvest()
        // The arbiter often has no host on the first read, just after the keyboard appears.
        // One short wait, then open anyway: Operator then asks you to swipe back.
        if HostAppResolver.currentHost(for: self) == nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.openAppNow() }
            return
        }
        openAppNow()
    }

    private func openAppNow() {
        var components = URLComponents(url: Shared.dictateURL, resolvingAgainstBaseURL: false)!
        let host = HostAppResolver.currentHost(for: self)
        if host == Shared.appBundleID {
            Breadcrumbs.note("starting dictation inside Operator without opening a URL")
            Signal.start.post()
            return
        }
        if let host { components.queryItems = [URLQueryItem(name: "host", value: host)] }
        Breadcrumbs.note("opening Operator, host \(host ?? "unknown")")
        let url = components.url!
        extensionContext?.open(url) { [weak self] opened in
            guard !opened else { return }
            DispatchQueue.main.async { self?.openThroughResponderChain(url) }
        }
    }

    private func openThroughResponderChain(_ url: URL) {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder {
            if current.isKind(of: UIApplication.self), let method = current.method(for: selector) {
                typealias Open = @convention(c) (AnyObject, Selector, URL, NSDictionary, Any?) -> Void
                unsafeBitCast(method, to: Open.self)(current, selector, url, NSDictionary(), nil)
                return
            }
            responder = current.next
        }
        model.showNotice("Open Operator once to start the microphone")
    }
}


@MainActor
final class KeyboardModel: ObservableObject {
    weak var controller: KeyboardViewController?
    @Published private(set) var state: DictationState = .idle
    @Published var fullAccess = true
    @Published var shift = false
    /// Double-tapped shift: capitals until shift is tapped again (as on iOS).
    @Published private(set) var capsLock = false
    @Published var numbers = false
    /// The second number page (#+=), reached through the shift key in number mode.
    @Published private(set) var symbols = false
    private var lastShiftTap: Date?
    @Published var trackpad = false
    /// How far iOS's sheet edge sits above our view (measured per appearance).
    @Published var sheetMargin: CGFloat = KeyboardMetrics.defaultSheetMargin
    /// How much of its own top room the keyboard drops for iOS's band (all of it: the handle sits
    /// 17 pt below the sheet edge either way).
    var topCut: CGFloat { sheetMargin }
    /// Keys under a finger now (drawn lit), and the top-row key swiped down to its number.
    @Published private(set) var pressedKeys: Set<String> = []
    @Published var swipedKey: String?
    @Published private(set) var strip = Suggestions.Strip(typed: nil, words: [])
    @Published private(set) var language: Language
    @Published private(set) var showActions = false
    @Published private(set) var noteSaved = false
    /// A short message over the strip (3 s): no connection, Full Access, an app error (/// 2026-10-04: not in the space bar).
    @Published private(set) var notice: String?
    /// The Operator server answered its last check (`ServerCheck`); the dictation key's dot.
    @Published private(set) var serverReachable = true
    /// The running dictation is paused, and how many seconds it has captured (the strip's timer).
    @Published private(set) var paused = false
    @Published private(set) var elapsed: Double = 0
    /// How far the bottom row has morphed toward the recording keys (0 idle, 1 recording).
    /// `dictateColor` follows a moment behind during a finger scrub, so the faces fade in 100 ms
    /// while the widths track the finger. `dictatePhase` says which of those is happening.
    @Published private(set) var dictate: CGFloat = 0
    @Published private(set) var dictateColor: CGFloat = 0
    enum DictatePhase: Equatable { case idle, scrub, settle }
    @Published private(set) var dictatePhase: DictatePhase = .idle
    private var settleWork: DispatchWorkItem?
    private var noticeTimer: Timer?
    /// While a dictation is in flight. One `.changed` can arrive before the app's writes are
    /// visible; the timer reads them again until the text or the error lands.
    private var resultWatch: Timer?
    private var lastPull = Date.distantPast
    /// A phrase was typed during this refresh. The field may not show it yet, so the result must
    /// not also type the whole transcript.
    private var typedPhraseThisRefresh = false
    private let errorHaptics = UINotificationFeedbackGenerator()

    private(set) var level: Float = 0
    private var lastMeterPull = -TimeInterval.infinity

    func refreshMeter(reload: () -> Void = Shared.commit) {
        guard canInsertDictation, state == .recording else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastMeterPull >= 0.04 else { return }
        lastMeterPull = now
        reload()
        readMeter()
    }

    private func readMeter() {
        level = defaults.float(forKey: Shared.Key.level)
        let seconds = defaults.double(forKey: Shared.Key.elapsed).rounded(.down)
        if seconds != elapsed { elapsed = seconds }
    }

    private let suggestions: Suggestions
    private let defaults = Shared.defaults
    /// A keyboard asked for a dictation and waits for its result (in the App Group, so it survives
    /// the keyboard process ending while the app opens). It waits for 5 minutes after its mic tap,
    /// and as long as the app, alive (its session heartbeat), still records or transcribes (a long
    /// dictation); a state left behind by an app that died does not count. The result itself is
    /// typed only within 5 minutes of its publication (`insertResultIfNew`), so an old result is
    /// never typed into a field opened later.
    private var waiting: Bool {
        get {
            let at = defaults.double(forKey: Shared.Key.requestedAt)
            guard at > 0 else { return false }
            let busy = [DictationState.recording.rawValue, DictationState.transcribing.rawValue]
                .contains(defaults.string(forKey: Shared.Key.state) ?? "") && Shared.sessionAlive
            return busy || Date().timeIntervalSince1970 - at < 300
        }
        set { defaults.set(newValue ? Date().timeIntervalSince1970 : 0, forKey: Shared.Key.requestedAt) }
    }
    /// The last dictation's text as inserted (with its leading space), for Undo.
    private var lastInsert: (id: String, text: String)?
    private var actionsTimer: Timer?
    private let haptics = UIImpactFeedbackGenerator(style: .light)

    deinit {
        resultWatch?.invalidate()
        Breadcrumbs.note("model freed")
    }

    init() {
        let saved = Language(rawValue: Shared.defaults.string(forKey: "keyboard.language") ?? "") ?? .nl
        suggestions = Suggestions(language: saved)
        language = saved
    }

    /// Set by the test app (Harness/); on the phone the controller's text proxy.
    var target: TextTarget?
    /// The app's text field, as it is.
    private var appField: TextTarget? { target ?? controller.map { ProxyTarget($0.textDocumentProxy) } }
    /// The app's text field for typing: what is typed, deleted and moved is remembered (TextMemory).
    private var field: TextTarget? { appField.map { RememberedField(base: $0, model: self) } }

    fileprivate func remembered(_ change: (inout TextMemory) -> Void) {
        change(&memory)
    }
    /// Where the keys type: the emoji search's query while searching, else the app's field.
    private var proxy: TextTarget? { searchField ?? field }
    private var before: String { proxy?.documentContextBeforeInput ?? "" }
    private var canInsertDictation: Bool { controller?.acceptsDictationResults ?? (target != nil) }

    var sessionAlive: Bool { Shared.sessionAlive }

    // MARK: Dictation state from the app

    func refresh() {
        refresh(pull: false)
    }

    /// `pull`: reload the app's writes now. The watch does, so a result that lost the race with
    /// its signal is still typed. Level ticks are throttled; they must not stall the waveform.
    private func refresh(pull: Bool) {
        // A queued signal/timer from an old controller must not consume even an error.
        guard canInsertDictation else { watchResults(false); return }
        defer { watchResults(waiting) }
        if pull || state != .recording || Date().timeIntervalSince(lastPull) >= 0.1 {
            Shared.commit()
            lastPull = Date()
        }
        insertPartialsIfNeeded()
        let new = DictationState(rawValue: defaults.string(forKey: Shared.Key.state) ?? "") ?? .idle
        if new == .recording {
            let nowPaused = defaults.bool(forKey: Shared.Key.paused)
            if nowPaused != paused { paused = nowPaused }
            readMeter()
            if !Shared.sessionAlive {  // the app stopped mid-recording
                if state != .idle { Breadcrumbs.note("recording but no session heartbeat: idle") }
                state = .idle
                return
            }
        }
        if new != state {
            Breadcrumbs.note("state \(state.rawValue) → \(new.rawValue) (session \(Shared.sessionAlive), waiting \(waiting))")
            let wasLive = state == .recording || state == .transcribing
            let nowLive = new == .recording || new == .transcribing
            if nowLive { setEmoji(false) }
            state = new
            if nowLive { holdDictate() }
            else if wasLive { settleDictate() }
        }
        if new != .recording, paused { paused = false }
        switch new {
        case .recording, .transcribing:
            break
        case .error:
            if waiting, let error = defaults.string(forKey: Shared.Key.error) {
                waiting = false
                showNotice(error)
                refreshServer()
            }
        case .idle:
            insertResultIfNew()
        }
    }

    private func insertResultIfNew() {
        // No blob yet (the idle state can arrive first): stay waiting and try again.
        // The request is still open, and the result is its own and at most 5 minutes old.
        let requestedAt = defaults.double(forKey: Shared.Key.requestedAt)
        guard canInsertDictation, requestedAt > 0, let result = Shared.readResult(),
              result.id != defaults.string(forKey: "keyboard.insertedID"),
              result.at >= requestedAt, Date().timeIntervalSince1970 - result.at < 300 else { return }
        // A counted phrase that is not in the field was dropped (the keyboard restarted, or the
        // insert did not land). Type the whole transcript then.
        let phrasesInserted = typedPhraseThisRefresh
            || (defaults.integer(forKey: "keyboard.insertedPartialSeq") > 0 && lastPhraseIsInTheField())
        let text = Shared.resultToInsert(phrasesInserted: phrasesInserted, tail: result.text, spoken: result.spoken)
        guard !text.isEmpty else {
            // The blob is complete and has nothing new to type.
            waiting = false
            defaults.set(result.id, forKey: "keyboard.insertedID")
            Shared.commit()
            return
        }
        // No field yet: keep the result, so a later refresh can still type it.
        guard let proxy else { return }
        waiting = false
        defaults.set(result.id, forKey: "keyboard.insertedID")
        if !phrasesInserted {
            // The whole transcript is in the field. A phrase that arrives late must not repeat it.
            defaults.set(1_000_000, forKey: "keyboard.insertedPartialSeq")
        }
        // No space before punctuation, nor before a line break (a tail that starts a paragraph or list item).
        let needsSpace = !(before.last.map { $0.isWhitespace } ?? true) && !(text.first.map { ".,!?;:".contains($0) || $0.isNewline } ?? false)
        let inserted = (needsSpace ? " " : "") + text
        controller?.probeInsertion(inserted, action: "dictation")
        let insertionRequested = ProcessInfo.processInfo.systemUptime
        proxy.insertText(inserted)
        // Proxy invocation only: UIKit gives no acknowledgement of visible host text.
        if let published = result.publishedUptime, insertionRequested >= published {
            defaults.set(["publicationToInsertionRequestMs": (insertionRequested - published) * 1000,
                          "proxyCallMs": (ProcessInfo.processInfo.systemUptime - insertionRequested) * 1000,
                          "resultID": result.id],
                         forKey: "diagnostics.lastInsertion")
        }
        Shared.commit()
        Breadcrumbs.note("dictation insert \(inserted.count) chars, host \(host ?? "unknown")\(phrasesInserted ? "" : " (phrase was missing)")")
        lastInsert = (result.id, inserted)
        noteSaved = false
        if suggestions.noteDictation(language: result.language) { languageChanged() }
        showActions = true
        actionsTimer?.invalidate()
        actionsTimer = Timer.scheduledTimer(withTimeInterval: 6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideActions() }
        }
        contextChanged()
    }

    /// Phrases the app streamed while this dictation was still recording. True when this call typed one.
    private func insertPartialsIfNeeded() {
        typedPhraseThisRefresh = false
        guard canInsertDictation, waiting else { return }
        // A recording without a heartbeat was left behind by an app that died: its phrases are old.
        if defaults.string(forKey: Shared.Key.state) == DictationState.recording.rawValue, !Shared.sessionAlive { return }
        let epoch = defaults.string(forKey: Shared.Key.partialEpoch) ?? ""
        if epoch != defaults.string(forKey: "keyboard.partialEpoch") {
            defaults.set(epoch, forKey: "keyboard.partialEpoch")
            defaults.set(0, forKey: "keyboard.insertedPartialSeq")
        }
        // No field yet: leave the phrases, so a later refresh can still type them.
        guard proxy != nil else { return }
        let seen = defaults.integer(forKey: "keyboard.insertedPartialSeq")
        var latest = seen
        for partial in Shared.readPartials() where partial.seq > seen && !partial.text.isEmpty {
            let piece = Shared.dictatedInsert(before: before, text: partial.text)
            if !piece.isEmpty {
                proxy?.insertText(piece)
                typedPhraseThisRefresh = true
                Breadcrumbs.note("phrase insert \(piece.count) chars")
            }
            latest = max(latest, partial.seq)
            if suggestions.noteDictation(language: partial.language) { languageChanged() }
        }
        if latest != seen {
            defaults.set(latest, forKey: "keyboard.insertedPartialSeq")
            Shared.commit()
            contextChanged()
        }
    }

    /// The newest live phrase is already in the text around the cursor.
    private func lastPhraseIsInTheField() -> Bool {
        guard let last = Shared.readPartials().last(where: {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else { return false }
        let needle = last.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let field = before + (proxy?.documentContextAfterInput ?? "")
        return field.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    /// A hidden keyboard must leave the shared request/result for the next visible field.
    func suspendResultWatch() { watchResults(false) }

    private func watchResults(_ on: Bool) {
        if on && canInsertDictation {
            guard resultWatch == nil else { return }
            resultWatch = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh(pull: true) }
            }
        } else {
            resultWatch?.invalidate()
            resultWatch = nil
        }
    }

    private func hideActions() {
        actionsTimer?.invalidate()
        showActions = false
    }

    func showNotice(_ message: String) {
        notice = message
        if fullAccess { errorHaptics.notificationOccurred(.error) }
        noticeTimer?.invalidate()
        noticeTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.notice = nil }
        }
    }

    /// Asks the server (`GET /health`) and updates the dot; true when it answered. Without an
    /// address (the app has not run yet) the keyboard does not block: the app reports problems.
    @discardableResult
    func checkServer() async -> Bool {
        let addresses = defaults.string(forKey: Shared.Key.serverAddresses) ?? ""
        guard fullAccess, !addresses.isEmpty else { return true }
        let ok = await ServerCheck.reachable(addresses: addresses) { Breadcrumbs.note($0) }
        if ok != serverReachable { Breadcrumbs.note("server reachable: \(ok)"); serverReachable = ok }
        return ok
    }

    func refreshServer() {
        Task { await checkServer() }
    }

    // MARK: Keys

    /// Key feedback, on touch-down (TouchSurface) and for the strip's buttons.
    func tapped() {
        if fullAccess { haptics.impactOccurred() }
    }

    func press(_ id: String) { pressedKeys.insert(id) }
    func release(_ id: String) { pressedKeys.remove(id) }

    func type(_ key: String) {
        Breadcrumbs.keystrokes += 1
        hideActions()
        let text = (shift || capsLock) && !numbers ? key.uppercased() : key
        if searchField == nil { controller?.probeInsertion(text, action: "key") }
        proxy?.insertText(text)
        if !capsLock { shift = false }
        afterTyping()
    }

    func space() {
        hideActions()
        proxy?.insertText(" ")
        afterTyping()
    }

    func returnKey() {
        proxy?.insertText("\n")
        afterTyping()
    }

    func deleteBackward() {
        proxy?.deleteBackward()
        contextChanged()
    }

    /// Delete held long enough: whole words back from the cursor (HeldDelete). A keyboard can
    /// only delete one character at a time, so the words are counted in the text before the
    /// cursor. Where the app gives no text, one character goes.
    func deleteWords(_ words: Int) {
        guard let proxy else { return }
        let length = HeldDelete.length(before: proxy.documentContextBeforeInput ?? "", words: words)
        for _ in 0..<max(1, length) { proxy.deleteBackward() }
        contextChanged()
    }

    // MARK: Space bar trackpad

    /// The keyboard's width, from its touch view: the field above it is about as wide.
    var keyboardWidth: CGFloat = 0
    /// What the keyboard knows of the field's text (TextMemory), and whose text it is.
    private var memory = TextMemory()
    private var memoryDocument: UUID?
    /// The held space bar's cursor, from the first travel until the finger lifts and the app has
    /// answered the last probe.
    private var trackpadCursor: TrackpadCursor?
    private var probeSince: TimeInterval?
    private var trackpadTimer: Timer?
    private var trackpadHeld = false
    /// How long the app gets to answer a move past the remembered text. It answered within
    /// 130 ms in the simulator; no answer means there is no text there.
    private static let probeTimeout: TimeInterval = 0.15

    /// Fits what the app shows of its text onto the memory. After every key and every move.
    private func remember() {
        guard searchField == nil, let field = appField else { return }
        remember(field, before: field.documentContextBeforeInput ?? "")
    }

    private func remember(_ field: TextTarget, before: String) {
        let document = field.documentIdentifier
        if document != memoryDocument {
            if trackpadCursor == nil { memory.reset() }
            memoryDocument = document
        }
        memory.observe(before: before, after: field.documentContextAfterInput ?? "", hasText: field.hasText)
    }

    /// How the field most likely lays out its text: the trackpad works its lines out from this.
    /// The keyboard cannot see the field. It knows the screen's width, the text size the user
    /// chose, and what kind of field asks for it.
    private var fieldLayout: TrackpadCursor.Field {
        let size = UIFont.preferredFont(forTextStyle: .body).pointSize
        guard let field = appField, keyboardWidth > 0, !Self.isOneLine(field) else { return TrackpadCursor.Field(width: nil, fontSize: size) }
        // The test app's probe field is known exactly: 16 pt beside it, 5 pt inside it.
        if host == ProductIdentity.harnessBundleID { return TrackpadCursor.Field(width: keyboardWidth - 42, fontSize: 17, exact: true) }
        // Operator's own note editor: 16 pt beside it, 5 pt inside it, 16 pt system font.
        if host == Shared.appBundleID { return TrackpadCursor.Field(width: keyboardWidth - 42, fontSize: 16, exact: true) }
        // A full-width text view with the usual margins; beside a message field there are buttons.
        let margins: CGFloat = messaging || field.returnKeyType == .send ? 130 : 42
        return TrackpadCursor.Field(width: keyboardWidth - margins, fontSize: size)
    }

    /// Fields that show one line: addresses, searches, and what a form asks for.
    static func isOneLine(_ field: TextTarget) -> Bool {
        if [.URL, .webSearch, .emailAddress, .numberPad, .phonePad, .decimalPad, .namePhonePad, .asciiCapableNumberPad].contains(field.keyboardType) { return true }
        return [.search, .go, .google, .yahoo, .join, .route, .next, .continue, .done].contains(field.returnKeyType)
    }

    /// Space has been held long enough.
    func trackpadBegan() {
        trackpadHeld = true
        trackpad = true
        trackpadCursor = nil
        remember()
    }

    /// The finger travelled `dx`, `dy` points (TrackpadMotion has already sped them up). Also
    /// called without travel, to take in the app's answer to a probe.
    func trackpadMoved(dx: CGFloat, dy: CGFloat) {
        if let search = searchField {
            // The emoji search's query is known whole.
            var whole = TextMemory(whole: search.text, cursor: search.cursor)
            var cursor = trackpadCursor ?? TrackpadCursor(field: TrackpadCursor.Field(width: nil))
            let offset = cursor.move(dx: dx, dy: dy, in: &whole)
            trackpadCursor = cursor
            if offset != 0 { search.adjustTextPosition(byCharacterOffset: offset) }
            return
        }
        guard let field = appField else { return }
        remember()
        let now = ProcessInfo.processInfo.systemUptime
        if memory.beyond != 0, let since = probeSince, now - since > Self.probeTimeout { memory.settle() }
        var cursor = trackpadCursor ?? TrackpadCursor(field: fieldLayout)
        let offset = cursor.move(dx: dx, dy: dy, in: &memory)
        trackpadCursor = cursor
        if offset != 0 { field.adjustTextPosition(byCharacterOffset: offset) }
        if memory.beyond == 0 {
            probeSince = nil
        } else if offset != 0 || probeSince == nil {
            probeSince = now
        }
        watchProbe()
    }

    /// The finger lifted. A probe still out is finished first, so the cursor ends where it should.
    func trackpadEnded() {
        trackpadHeld = false
        trackpad = false
        if trackpadCursor?.isSettled ?? true || searchField != nil { finishTrackpad() } else { watchProbe() }
    }

    private func finishTrackpad() {
        trackpadTimer?.invalidate()
        trackpadTimer = nil
        trackpadCursor = nil
        probeSince = nil
        contextChanged()
    }

    /// While travel is not yet settled (a probe is out), look for the app's answer even when the
    /// finger rests or has lifted.
    private func watchProbe() {
        guard let cursor = trackpadCursor, !cursor.isSettled, searchField == nil else {
            trackpadTimer?.invalidate()
            trackpadTimer = nil
            return
        }
        guard trackpadTimer == nil else { return }
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.trackpadCursor != nil else { return }
                self.trackpadMoved(dx: 0, dy: 0)
                if self.trackpadCursor?.isSettled ?? true, !self.trackpadHeld { self.finishTrackpad() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        trackpadTimer = timer
    }

    /// The shift key: in number mode it switches to the symbols page and back; otherwise a tap
    /// toggles shift, a double tap (within 0.3 s) locks capitals, and a tap ends caps lock.
    func shiftTapped() {
        if numbers {
            symbols.toggle()
            return
        }
        let now = Date()
        if capsLock {
            capsLock = false
            shift = false
        } else if let last = lastShiftTap, now.timeIntervalSince(last) < 0.3 {
            capsLock = true
            shift = true
        } else {
            shift.toggle()
        }
        lastShiftTap = now
    }

    func toggleNumbers() {
        numbers.toggle()
        symbols = false
    }

    private func afterTyping() {
        guard searchField == nil else { return }  // a search query is not the field's text
        contextChanged(typed: true)
    }

    /// The text around the cursor changed: new suggestions, and a capital at a sentence start.
    /// The keyboard is in a messaging app (emoji suggestions): its host app, or a Send return key.
    var messaging = false

    /// Minimal mode (the handle switches): the full keyboard's bottom row. Remembered per host app
    /// (once the host is known), else for all apps.
    @Published private(set) var minimal = Shared.defaults.bool(forKey: "keyboard.minimal")
    var host: String? {
        didSet {
            guard let host, oldValue != host, let saved = defaults.object(forKey: "keyboard.minimal.\(host)") as? Bool,
                  saved != minimal else { return }
            minimal = saved
            controller?.updateHeight()
        }
    }

    func toggleMinimal() {
        tapped()
        setMinimal(!minimal)
    }

    /// The handle (tap or swipe; it plays its own haptic) and toggleMinimal.
    func setMinimal(_ on: Bool) {
        guard on != minimal else { return }
        minimal = on
        if !on { contextChanged() }
        if on {
            endEmojiSearch()
            emojiOpen = false
        }
        defaults.set(minimal, forKey: "keyboard.minimal")
        if let host { defaults.set(minimal, forKey: "keyboard.minimal.\(host)") }
        controller?.updateHeight()
    }
    /// The field wants suggestions (autocorrection not switched off); otherwise no bar.
    @Published private(set) var wantsSuggestions = true

    /// As Apple's keyboard: a suggestion bar (with sentence starters in an empty field) in normal
    /// text fields; none in search, URL and email fields or with autocorrection off.
    static func wantsSuggestions(_ field: TextTarget) -> Bool {
        if field.autocorrectionType == .no { return false }
        if [.search, .google, .yahoo].contains(field.returnKeyType) { return false }
        if [.URL, .webSearch, .emailAddress].contains(field.keyboardType) { return false }
        return true
    }

    func setWantsSuggestions(_ wants: Bool) {
        if wants != wantsSuggestions { wantsSuggestions = wants }
    }

    private struct StripInput: Equatable {
        let text: String
        let language: Language
        let emojis: Bool
    }
    private var lastStripInput: StripInput?

    func contextChanged(typed: Bool = false) {
        guard searchField == nil else { return }  // the strip is the search field then
        // The space bar trackpad is at work: the app's news is its answer, nothing else yet.
        if let cursor = trackpadCursor {
            if !cursor.isSettled { trackpadMoved(dx: 0, dy: 0) }
            return
        }
        let field = appField
        let text = field?.documentContextBeforeInput ?? ""
        if let field { remember(field, before: text) }
        if typed, suggestions.noteTyping(before: text) { languageChanged() }
        let wants = field.map(Self.wantsSuggestions) ?? true
        setWantsSuggestions(wants)
        if wants, !minimal, !emojiOpen {
            let input = StripInput(text: text, language: language, emojis: messaging || field?.returnKeyType == .send)
            if input != lastStripInput {
                lastStripInput = input
                let updated = suggestions.strip(before: text, emojis: input.emojis, starters: true)
                if strip != updated { strip = updated }
            }
        }
        let sentenceStart = text.isEmpty || text.hasSuffix(". ") || text.hasSuffix("? ") || text.hasSuffix("! ") || text.hasSuffix("\n")
        if field.map({ $0.autocapitalizationType != .none }) ?? true, sentenceStart, !numbers, !capsLock { shift = true }
    }

    private func languageChanged() {
        language = suggestions.language
        defaults.set(language.rawValue, forKey: "keyboard.language")
    }

    // MARK: Strip

    func choose(_ word: String, isTyped: Bool) {
        tapped()
        let partial = Suggestions.partialWord(before)
        if !isTyped {
            for _ in 0..<partial.count { proxy?.deleteBackward() }
            proxy?.insertText(word)
            if suggestions.noteChosen(word) { languageChanged() }
        }
        proxy?.insertText(" ")
        afterTyping()
    }

    /// The emoji key: the grid takes the key rows. ABC closes it.
    @Published private(set) var emojiOpen = false
    /// Frequently used, newest first. Remembered in the App Group.
    @Published private(set) var recentEmoji: [String] = KeyboardModel.storedRecent()

    func toggleEmoji() {
        guard state != .recording, state != .transcribing else { return }
        setEmoji(!emojiOpen)
    }

    func setEmoji(_ on: Bool) {
        guard !on || !minimal, on != emojiOpen else { return }
        if !on { endEmojiSearch() }
        // The keys under a finger are replaced now; their touch may never end on them.
        pressedKeys.removeAll()
        emojiOpen = on
        if !on { contextChanged() }
        controller?.updateHeight()
    }

    // Emoji search (as Apple's): the field above the grid brings the letters
    // back, with a row of results above them. The keys type the query then, not into the app.

    @Published private(set) var emojiSearching = false
    @Published private(set) var emojiQuery = ""
    /// Where the query's caret is, in characters (space held moves it, as in a field).
    @Published private(set) var emojiQueryCursor = 0
    /// The results: Frequently Used until something is typed.
    @Published private(set) var emojiResults: [String] = []
    private var searchField: EmojiSearchField?

    /// The search field was tapped.
    func openEmojiSearch() {
        guard emojiOpen, !emojiSearching else { return }
        tapped()
        hideActions()
        let field = EmojiSearchField()
        field.changed = { [weak self, weak field] in
            guard let self, let field, self.searchField === field else { return }
            if field.text != self.emojiQuery {
                self.emojiQuery = field.text
                // Frequently Used does not reorder while it is shown: an emoji just picked stays put.
                self.emojiResults = field.text.isEmpty ? self.recentEmoji : EmojiCatalog.search(field.text, recent: self.recentEmoji)
            }
            self.emojiQueryCursor = field.cursor
        }
        searchField = field
        shift = false
        capsLock = false
        numbers = false
        symbols = false
        emojiResults = recentEmoji
        pressedKeys.removeAll()
        emojiSearching = true
        controller?.updateHeight()
    }

    /// The field's X: back to the emoji grid.
    func closeEmojiSearch() {
        guard emojiSearching else { return }
        tapped()
        endEmojiSearch()
        controller?.updateHeight()
    }

    private func endEmojiSearch() {
        guard emojiSearching else { return }
        searchField = nil
        emojiSearching = false
        emojiQuery = ""
        emojiQueryCursor = 0
        emojiResults = []
        numbers = false
        symbols = false
        contextChanged()
    }

    /// An emoji from the grid or the search results: type it and keep the view open. It moves to
    /// the front of Frequently Used.
    func insertEmoji(_ emoji: String) {
        tapped()
        hideActions()
        field?.insertText(emoji)
        recentEmoji = Array(([emoji] + recentEmoji.filter { $0 != emoji }).prefix(32))
        defaults.set(recentEmoji.joined(separator: "\n"), forKey: "keyboard.emoji.recent")
        afterTyping()
    }

    private static func storedRecent() -> [String] {
        let saved = Shared.defaults.string(forKey: "keyboard.emoji.recent") ?? ""
        let list = saved.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        return list.isEmpty ? EmojiSuggestions.recentStart : list
    }

    /// An emoji suggestion replaces the word being typed, as on Apple's keyboard.
    func chooseEmoji(_ emoji: String) {
        tapped()
        for _ in 0..<Suggestions.partialWord(before).count { proxy?.deleteBackward() }
        proxy?.insertText(emoji + " ")
        afterTyping()
    }

    func undo() {
        tapped()
        if let last = lastInsert, before.hasSuffix(last.text) {
            for _ in 0..<last.text.count { proxy?.deleteBackward() }
        }
        lastInsert = nil
        hideActions()
        contextChanged()
    }

    func saveNote() {
        tapped()
        guard let id = lastInsert?.id else { return }
        defaults.set(id, forKey: Shared.Key.noteRequestID)
        Signal.saveNote.post()
        noteSaved = true
        actionsTimer?.invalidate()
        actionsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideActions() }
        }
    }

    // MARK: Dictation

    /// The finger is sliding down return. Widths and marks follow it with no animation.
    func scrubDictate(_ progress: CGFloat) {
        settleWork?.cancel()
        let clamped = min(1, max(0, progress))
        var off = Transaction()
        off.disablesAnimations = true
        withTransaction(off) {
            dictatePhase = clamped > 0 ? .scrub : .idle
            dictate = clamped
        }
        dictateColor = clamped
    }

    /// Release. Past the threshold, hold the preview and start dictation. Short of it, ease back
    /// and do not insert the newline.
    func finishDictateScrub(commit: Bool) {
        if commit {
            settleWork?.cancel()
            var off = Transaction()
            off.disablesAnimations = true
            withTransaction(off) {
                dictate = 1
                dictatePhase = .scrub
            }
            dictateColor = 1
            micTapped()
        } else {
            settleDictate()
        }
    }

    /// Ease the bottom row back to the idle keys. The phase turns on first, then the value
    /// moves, so the widths actually animate.
    func settleDictate() {
        settleWork?.cancel()
        dictatePhase = .settle
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                withAnimation(.easeOut(duration: 0.1)) {
                    self.dictate = 0
                    self.dictateColor = 0
                }
                let done = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.dictate == 0, self.dictatePhase == .settle else { return }
                        self.dictatePhase = .idle
                    }
                }
                self.settleWork = done
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: done)
            }
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: work)
    }

    /// Recording is on: the row sits at the recording keys.
    private func holdDictate() {
        settleWork?.cancel()
        dictatePhase = .idle
        withAnimation(.easeOut(duration: 0.1)) {
            dictate = 1
            dictateColor = 1
        }
    }

    func micTapped() {
        Breadcrumbs.note("mic tapped in state \(state.rawValue), session \(Shared.sessionAlive), full access \(fullAccess)")
        guard fullAccess else {
            showNotice("Allow Full Access for Operator")
            if state != .recording { settleDictate() }
            return
        }
        switch state {
        case .recording:
            postStop()
        case .transcribing:
            break
        case .idle, .error:
            hideActions()
            if serverReachable { startDictation(); return }
            // The last check failed: ask again first (Wi-Fi or WireGuard may be back).
            Task {
                if await checkServer() { startDictation() }
                else {
                    showNotice("No connection to the Operator server")
                    settleDictate()
                }
            }
        }
    }

    private func startDictation() {
        notice = nil
        Shared.commit()
        // Until the app handles Start, its old phrases still belong to the previous request
        // (which may have been cancelled). The app's next epoch resets the sequence to zero.
        defaults.set(defaults.string(forKey: Shared.Key.partialEpoch) ?? "", forKey: "keyboard.partialEpoch")
        defaults.set(1_000_000, forKey: "keyboard.insertedPartialSeq")
        defaults.removeObject(forKey: Shared.Key.error)
        // This request: its time and the app we type in (the app decides the layout by it, every
        // time; it reads the host of the request it starts, by the time).
        let now = Date().timeIntervalSince1970
        defaults.set(["at": now, "host": host ?? controller.flatMap { HostAppResolver.currentHost(for: $0) } ?? ""], forKey: Shared.Key.request)
        defaults.set(now, forKey: Shared.Key.requestedAt)
        Shared.commit() // persist the request before the URL handoff can end this extension
        watchResults(true)
        if emojiOpen { setEmoji(false) }
        if Shared.sessionAlive { Signal.start.post() } else { controller?.openApp() }
    }

    /// The strip's Pause / Resume while recording.
    func togglePause() {
        guard state == .recording else { return }
        tapped()
        paused.toggle()
        (paused ? Signal.pause : Signal.resume).post()
    }

    /// The strip's Cancel: drop the recording, insert nothing.
    func cancelDictation() {
        guard state == .recording else { return }
        tapped()
        waiting = false
        Shared.commit()
        Signal.cancel.post()
    }

    /// Stop: insert the text and leave the cursor where it is. No extra return.
    func stopDictation() {
        guard state == .recording else { return }
        postStop()
    }

    /// The stop, with the tap's time for the app's timing (`keyboard.stopTapUptime`).
    private func postStop() {
        defaults.set(ProcessInfo.processInfo.systemUptime, forKey: Shared.Key.stopTapUptime)
        Shared.commit()
        Signal.stop.post()
    }
}

/// The emoji search's query as a text field, so the keys, delete and the space bar trackpad work
/// on it as they do in an app. No capitals and no suggestions.
@MainActor
final class EmojiSearchField: TextTarget {
    private(set) var text = ""
    private(set) var cursor = 0
    var changed: () -> Void = {}

    let autocorrectionType: UITextAutocorrectionType = .default
    let autocapitalizationType: UITextAutocapitalizationType = .none
    let returnKeyType: UIReturnKeyType = .default
    let keyboardType: UIKeyboardType = .default
    let documentIdentifier: UUID? = UUID()
    var hasText: Bool { !text.isEmpty }

    var documentContextBeforeInput: String? { String(text.prefix(cursor)) }
    var documentContextAfterInput: String? { String(text.dropFirst(cursor)) }

    func insertText(_ inserted: String) {
        text.insert(contentsOf: inserted, at: text.index(text.startIndex, offsetBy: cursor))
        cursor += inserted.count
        changed()
    }

    func deleteBackward() {
        guard cursor > 0 else { return }
        text.remove(at: text.index(text.startIndex, offsetBy: cursor - 1))
        cursor -= 1
        changed()
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        cursor = max(0, min(text.count, cursor + offset))
        changed()
    }
}

/// The app's field, with the keyboard's memory of its text kept in step with what is typed.
@MainActor
final class RememberedField: TextTarget {
    private let base: TextTarget
    private unowned let model: KeyboardModel
    init(base: TextTarget, model: KeyboardModel) {
        self.base = base
        self.model = model
    }

    var documentContextBeforeInput: String? { base.documentContextBeforeInput }
    var documentContextAfterInput: String? { base.documentContextAfterInput }
    var autocorrectionType: UITextAutocorrectionType { base.autocorrectionType }
    var autocapitalizationType: UITextAutocapitalizationType { base.autocapitalizationType }
    var returnKeyType: UIReturnKeyType { base.returnKeyType }
    var keyboardType: UIKeyboardType { base.keyboardType }
    var hasText: Bool { base.hasText }
    var documentIdentifier: UUID? { base.documentIdentifier }

    func insertText(_ text: String) {
        base.insertText(text)
        model.remembered { $0.insert(text) }
    }

    func deleteBackward() {
        base.deleteBackward()
        model.remembered { $0.deleteBackward() }
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        base.adjustTextPosition(byCharacterOffset: offset)
        model.remembered { $0.move(by: offset) }
    }
}
