import SwiftUI
import AppKit
import DesignKit
import OperatorCore
import OperatorPlatform
import OperatorCommands

/// A page in the main window: the sidebar sections and Settings.
enum Page: String, CaseIterable, Identifiable {
    case setup, transcriptions, commands, saved, dictionary, triggers, settings

    var id: String { rawValue }

    /// The sidebar item.
    var title: String {
        switch self {
        case .setup: "Set up"
        case .transcriptions: "Transcriptions"
        case .commands: "Commands"
        case .saved: "Saved commands"
        case .dictionary: "Dictionary"
        case .triggers: "Triggers"
        case .settings: "Settings"
        }
    }

    /// The title in the page's top bar.
    var pageTitle: String { self == .setup ? "Welcome to Operator" : title }

    var icon: KitIcon {
        switch self {
        case .setup: .setup
        case .transcriptions: .transcript
        case .commands: .bolt
        case .saved: .bookmark
        case .dictionary: .dictionary
        case .triggers: .trigger
        case .settings: .settings
        }
    }
}

/// A notice at the top of the current page: a missing permission, a model or helper error.
struct PageNotice: Identifiable {
    struct Action {
        var title: String
        var run: @MainActor () -> Void
    }
    var id: String
    var text: String
    var icon: KitIcon = .warning
    enum Tone { case info, warning, error }
    var tone: Tone
    var actions: [Action] = []
}

/// The sidebar's status card while the models download or load.
struct LoadingCard: Equatable {
    var title: String
    var message: String
    /// 0–1 while the length is known.
    var progress: Double?
}

/// The window's state and Operator's: settings, transcripts, the Dictionary and the dictation
/// coordinator, shared by the window, the menu-bar item and ⌘,. Settings are saved on every change
/// and passed on to the coordinator.
@MainActor @Observable
final class AppModel {
    static let shared: AppModel = {
        #if DEBUG
        if MacDemo.enabled { return MacDemo.makeModel() }
        #endif
        return OperatorServices.makeModel()
    }()

    var page: Page = .transcriptions
    var settings: OperatorSettings {
        didSet { if settings != oldValue { settingsChanged(from: oldValue) } }
    }
    let history: TranscriptHistory
    let dictionary: DictionaryModel
    let coordinator: DictationCoordinator
    var commands: VoiceCommands!
    /// Set up stays in the sidebar until it is finished or skipped (only on a new install).
    var setupOpen: Bool
    /// Set up's practice dictation counts from here.
    @ObservationIgnored let setupSince = Date()

    /// operator-native reported the permissions at least once (before that, nothing is missing).
    var permissionsKnown = false
    /// The keyboard state the event tap last reported; nil until it has.
    var keyboard: KeyboardStatus?
    var localAPI: LocalAPIStatus?
    var localAPIError: String?
    var localAPIBusy = false
    /// Settings → Local API's allowed websites and activity (the Local API's origin gate).
    @ObservationIgnored var websites: ApiWebsitesModel?
    var loginItem: LoginItem.Status = .disabled
    var loginItemError: String?
    /// The shortcut recorder listens.
    var recordingShortcut = false
    /// Why the last recorded shortcut was refused, shown under the row.
    var shortcutError: String?
    var settingsError: String?
    var updateError: String?

    /// Detects silent in-place `.app` swaps on disk and coordinates safe idle relaunch.
    let updater: UpdateWatcher

    /// The Operator platform account: device token, sign-in, Dictionary sync, transcript upload (Server/).
    var server = ServerAccountModel()
    @ObservationIgnored var services: OperatorServices?
    @ObservationIgnored let store: StateStore?
    @ObservationIgnored let memoryBytes: UInt64
    /// The main window, once SwiftUI has made it. It is hidden, never closed.
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored let reviewWindows = TranscriptReviewWindows()

    func review(_ run: Run) {
        OperatorApp.menuBarPanel.close()
        reviewWindows.open(run.id, history: history)
    }
    /// One click grades a transcription as right; the review keeps the history of marks.
    func markCorrect(_ run: Run) {
        Task {
            do { try await history.markFault(run.id, source: .neither) }
            catch { settingsError = "Could not mark the transcription as correct: \(error)" }
        }
    }

    init(settings: OperatorSettings, history: TranscriptHistory, dictionary: DictionaryModel, coordinator: DictationCoordinator,
         store: StateStore?, memoryBytes: UInt64) {
        self.settings = settings
        self.history = history
        self.dictionary = dictionary
        self.coordinator = coordinator
        self.store = store
        self.memoryBytes = memoryBytes
        self.updater = UpdateWatcher(isRestartAllowed: {
            !(coordinator.status.isCapturing || coordinator.status == .transcribing)
        })
        setupOpen = settings.needsSetup(runs: history.runs)
        page = setupOpen ? .setup : .transcriptions
    }

    // MARK: Navigation

    /// Command pages follow the Commands switch.
    var sections: [Page] { (setupOpen ? [.setup] : []) + [.transcriptions] + (settings.voiceCommands ? [.commands, .saved] : []) + [.dictionary] + (settings.voiceCommands ? [.triggers] : []) }

    func show(_ page: Page) {
        self.page = page
        showWindow()
    }

    func showWindow() {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// The window became key: permissions and microphones may have changed meanwhile.
    func windowBecameKey() {
        coordinator.refreshPermissions()
        if let status = services?.keyboardStatus() { keyboardChanged(status) }
    }

    func finishSetup() {
        settings.onboarded = true
        setupOpen = false
        if page == .setup { page = .transcriptions }
    }

    // MARK: Settings

    private func settingsChanged(from old: OperatorSettings) {
        if settings.server != old.server { server.destinationChanged() }
        if let store {
            do { try store.save(settings); settingsError = nil } catch { settingsError = "Settings could not be saved: \(error)" }
        }
        commands?.isEnabled = settings.voiceCommands
        services?.setCommandsEnabled(settings.voiceCommands)
        if !settings.voiceCommands, [.commands, .saved, .triggers].contains(page) { page = .transcriptions }
        coordinator.settings = dictationSettings
        if settings.shortcut != old.shortcut, let services {
            do throws(HotKeyRegistrationError) {
                try services.apply(Shortcut.setting(settings.shortcut))
            } catch {
                shortcutError = error.message
                settings.shortcut = old.shortcut
            }
        }
    }

    var dictationSettings: DictationSettings {
        DictationSettings(settings, dictionaryEnabled: dictionary.enabled, memoryBytes: memoryBytes, deviceToken: server.deviceToken)
    }

    var shortcut: Shortcut { Shortcut.setting(settings.shortcut) }

    var dictionaryEnabled: Bool {
        get { dictionary.enabled }
        set {
            dictionary.enabled = newValue
            coordinator.settings = dictationSettings
        }
    }

    func chooseMicrophone(_ uid: String) {
        settings.microphoneName = coordinator.microphones.first { $0.uid == uid }?.name ?? ""
        settings.microphone = uid
    }

    // MARK: Dictation shortcut

    func startRecordingShortcut() {
        shortcutError = nil
        recordingShortcut = true
        services?.recordShortcut(true)
    }

    func cancelRecordingShortcut() {
        recordingShortcut = false
        services?.recordShortcut(false)
    }

    /// The recorder finished (from the event tap).
    func shortcutRecorded(_ recorded: RecordedShortcut) {
        recordingShortcut = false
        services?.recordShortcut(false)
        switch recorded {
        case .shortcut(let shortcut): choose(shortcut.recorded(keepingModeOf: self.shortcut))
        case .error(let message): shortcutError = message
        case .cancelled: break
        }
    }

    /// Another mode for the same keys, or a recorded shortcut.
    func choose(_ shortcut: Shortcut) {
        if let conflict = shortcut.conflict {
            shortcutError = conflict
            return
        }
        shortcutError = nil
        settings.shortcut = shortcut.name
    }

    // MARK: Keyboard, permissions and the helpers

    func keyboardChanged(_ status: KeyboardStatus) {
        keyboard = status
        coordinator.updateKeyboardPermissions(accessibility: status.accessibility, hotkey: status.hotkey, secureInput: status.secureInput)
    }

    func noteHelperEvent(_ event: HelperEvent) {
        if event.kind == .permissions { permissionsKnown = true }
    }

    func copy(_ text: String) {
        #if DEBUG
        if MacDemo.enabled, TranscriptReviewProbe.output != nil {
            TranscriptReviewProbe.clipboard.clearContents()
            TranscriptReviewProbe.clipboard.setString(text, forType: .string)
            return
        }
        #endif
        if let services {
            services.copy(text)
        } else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    func requestKeyboardPermission() {
        KeyboardPermissions.requestAccessibility()
    }

    enum PrivacyPane: String {
        case microphone = "Privacy_Microphone"
        case accessibility = "Privacy_Accessibility"
    }

    func openPrivacySettings(_ pane: PrivacyPane) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane.rawValue)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Open at login and Local API

    func setLoginItem(_ enabled: Bool) {
        guard services != nil else { loginItem = enabled ? .enabled : .disabled; return }
        do throws(LoginItemError) {
            loginItem = try LoginItem.set(enabled)
            loginItemError = nil
        } catch {
            loginItemError = error.message
            loginItem = LoginItem.status
        }
    }

    func setLocalAPI(_ enabled: Bool) {
        guard let services else {
            localAPI?.enabled = enabled
            return
        }
        localAPIBusy = true
        Task {
            do throws(ControlError) {
                localAPI = try await services.setLocalAPI(enabled)
                localAPIError = nil
            } catch {
                localAPIError = error.message
            }
            localAPIBusy = false
        }
    }

    /// True while dictation is arming, recording, or transcribing (never interrupt for an update).
    var isDictationActive: Bool {
        coordinator.status.isCapturing || coordinator.status == .transcribing
    }

    func restartForUpdate() {
        guard !isDictationActive else { return }
        updateError = nil
        do {
            _ = try updater.restart()
        } catch {
            updateError = "Could not restart Operator to apply the update: \(error.localizedDescription)"
        }
    }

    // MARK: The status card and notices

    /// The card shows only while a model downloads or loads.
    var loadingCard: LoadingCard? {
        if coordinator.status == .loading {
            return LoadingCard(title: "Getting ready", message: coordinator.message, progress: coordinator.downloadProgress)
        }
        if !coordinator.status.isBusy, coordinator.loaded != nil, let cleanup = coordinator.cleanupState,
           cleanup.state == .downloading || cleanup.state == .loading {
            return LoadingCard(title: "Getting ready", message: cleanup.message ?? "Loading \(settings.cleanupEngine.name)…",
                               progress: cleanup.percent.map { $0 / 100 })
        }
        return nil
    }

    /// What is missing or failed, with what to do about it.
    var notices: [PageNotice] {
        var notices: [PageNotice] = []
        let c = coordinator
        if let notice = c.openAINotice {
            notices.append(PageNotice(id: "openAI", text: notice, tone: .warning, actions: [
                .init(title: "Remote transcription") { [weak self] in self?.page = .settings },
                .init(title: "Dismiss") { [c] in c.openAINotice = nil }
            ]))
        }
        if let failed = c.workerFailed {
            notices.append(PageNotice(id: "worker", text: failed.message, tone: .error,
                                      actions: [.init(title: "Retry") { [c] in c.retryWorker() }]))
        } else if !c.error.isEmpty {
            let modelFailed = c.loaded != c.selected && c.status != .loading
            notices.append(PageNotice(id: "error", text: c.error, tone: .error,
                                      actions: modelFailed ? [.init(title: "Retry") { [c] in c.retryModel() }] : []))
        }
        if let cleanup = c.cleanupState, cleanup.state == .error {
            let actions: [PageNotice.Action] = [.init(title: "Retry") { [c] in c.retryCleanup() }]
            notices.append(PageNotice(id: "cleanup", text: "\(settings.cleanupEngine.name) could not load. \(cleanup.message ?? "") Dictation works without it.",
                                      tone: .warning, actions: actions))
        }
        if permissionsKnown && !c.permissions.microphone {
            notices.append(PageNotice(id: "microphone", text: "Allow Operator to use the microphone, so it can hear you.", icon: .microphone,
                                      tone: .warning, actions: [
                                        .init(title: "Allow") { [c] in c.requestMicrophonePermission() },
                                        .init(title: "Open Settings") { [weak self] in self?.openPrivacySettings(.microphone) },
                                      ]))
        }
        if let keyboard, !keyboard.hotkey {
            notices.append(PageNotice(id: "keyboard", text: "Allow Operator to use the keyboard, for the dictation shortcut and to paste.",
                                      tone: .warning, actions: [
                                        .init(title: "Allow") { [weak self] in self?.requestKeyboardPermission() },
                                        .init(title: "Open Settings") { [weak self] in self?.openPrivacySettings(.accessibility) },
                                      ]))
        }
        if let error = localAPIError ?? localAPI?.error {
            notices.append(PageNotice(id: "api", text: error, tone: .error))
        }
        if let error = history.saveError ?? settingsError {
            notices.append(PageNotice(id: "save", text: error, tone: .error))
        }
        if let error = updateError {
            notices.append(PageNotice(id: "update", text: error, tone: .error, actions: [
                .init(title: "Dismiss") { [weak self] in self?.updateError = nil }
            ]))
        }
        return notices
    }
}
