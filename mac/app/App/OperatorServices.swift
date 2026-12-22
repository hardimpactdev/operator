import AppKit
import Foundation
import OperatorCore
import OperatorPlatform
import OperatorCommands

/// Operator's settings; SwiftUI's `Settings` scene has the same name (this file imports no SwiftUI).
typealias OperatorSettings = Settings

/// Where Operator keeps its data: `~/Library/Application Support/com.nckrtl.operator` (the helpers' data
/// folder, with `models/`, `helpers.log` and `control.json`) and its `state/` folder.
///
/// Debug builds only: `OPERATOR_DATA_FOLDER=<dir>` uses another data folder (and `$HOME` for the
/// legacy import), and `OPERATOR_API_PORT=<port>` turns the Local API on at that port inside it.
/// `OPERATOR_NO_KEYBOARD=1` starts no event tap and no hot keys, so a test run beside the installed
/// Operator does not answer its shortcut. Shipped builds ignore all three.
struct OperatorPaths {
    static let bundleID = ProductIdentity.bundleID

    var home: URL
    var data: URL
    var state: URL { data.appending(path: "state", directoryHint: .isDirectory) }
    var control: URL { data.appending(path: "control.json", directoryHint: .notDirectory) }
    /// The Local API port to force (debug only, with a data folder of its own).
    var apiPort: UInt16?
    var keyboard = true

    static func current() -> OperatorPaths {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var paths = OperatorPaths(home: home, data: ProductIdentity.dataURL(home: home))
        #if DEBUG
        if DemoStorage.enabled {
            return OperatorPaths(home: DemoStorage.home, data: DemoStorage.data, keyboard: false)
        }
        let environment = ProcessInfo.processInfo.environment
        if let folder = environment["OPERATOR_DATA_FOLDER"], !folder.isEmpty {
            paths.data = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL
            paths.home = URL(fileURLWithPath: environment["HOME"] ?? folder, isDirectory: true)
            paths.apiPort = environment["OPERATOR_API_PORT"].flatMap { UInt16($0) }
        }
        if environment["OPERATOR_NO_KEYBOARD"] == "1" { paths.keyboard = false }
        #endif
        return paths
    }
}

/// The running services behind the window: the helpers, the dictation coordinator, the keyboard
/// (event tap, Carbon hot keys, the fast start path) and the Local API. Port of main.rs's setup.
@MainActor
final class OperatorServices {
    let paths: OperatorPaths
    let store: StateStore
    let supervisor: HelperSupervisor
    let board = StatusBoard()
    let localAPI: LocalAPI
    private(set) var router: GestureRouter?
    private(set) var hotKeys: HotKeys?
    private(set) var eventTap: EventTap?
    private var pump: Task<Void, Never>?
    private weak var model: AppModel?

    /// Runs the one-time import, loads the state and builds the model. Nothing starts yet.
    static func makeModel() -> AppModel {
        #if DEBUG
        DemoStorage.require(!DemoStorage.enabled, "Demo mode cannot construct live services")
        #endif
        let paths = OperatorPaths.current()
        let store = StateStore(folder: paths.state)
        let resources = Bundle.main.resourceURL ?? URL(fileURLWithPath: Bundle.main.bundlePath).appending(path: "Contents/Resources")
        let supervisor = HelperSupervisor(configuration: HelperConfiguration(resources: resources, dataFolder: paths.data))
        let services = OperatorServices(paths: paths, store: store, supervisor: supervisor)
        let history = TranscriptHistory(store: store)
        let dictionary = DictionaryModel(store: store)
        let settings = store.settings()
        let memory = ProcessInfo.processInfo.physicalMemory
        let relay = DictationStatusRelay(
            status: { [weak services] status in services?.publish(status) },
            activation: { [weak services] activation in services?.router?.publish(ActivationSnapshot(activation)) })
        // Final dictations go to the Operator platform's history once this Mac is signed in.
        let server = ServerAccountModel()
        let commands = VoiceCommands(storage: CommandStorage(store: store), channel: supervisor, system: MacCommandSystem(home: paths.home), enabled: settings.voiceCommands)
        let coordinator = DictationCoordinator(
            channel: supervisor, keys: SystemPasteKeys(), runs: history, words: dictionary, statusSink: relay, uploader: server,
            commandRouter: commands, settings: DictationSettings(settings, dictionaryEnabled: dictionary.enabled, memoryBytes: memory))
        coordinator.openAIClient = OpenAIClient(keys: OpenAIKeychain())
        coordinator.openAIAudio = supervisor.openAIAudio
        let model = AppModel(settings: settings, history: history, dictionary: dictionary, coordinator: coordinator,
                             store: store, memoryBytes: memory)
        model.commands = commands
        commands.coordinator = coordinator
        commands.onActivity = { [weak model] in model?.settings.panelView = .commands }
        model.services = services
        model.server = server
        model.websites = ApiWebsitesModel(settings: services.localAPI.service.gate)
        services.model = model
        return model
    }

    private init(paths: OperatorPaths, store: StateStore, supervisor: HelperSupervisor) {
        self.paths = paths
        self.store = store
        self.supervisor = supervisor
        localAPI = LocalAPI(configURL: paths.control, prompter: WebsitePrompt())
    }

    // MARK: Start and stop

    func start() {
        guard let model else { return }
        let coordinator = model.coordinator
        let events = supervisor.events
        pump = Task { @MainActor [weak model] in
            for await event in events {
                model?.commands.handle(event)
                model?.noteHelperEvent(event)
                coordinator.handle(event)
            }
        }
        if paths.keyboard { startKeyboard(shortcut: Shortcut.setting(model.settings.shortcut)) }
        startLocalAPI()
        model.server.attach(model, client: MacIdentity.client())
        coordinator.launch()
        coordinator.refreshPermissions()
        model.loginItem = LoginItem.status
    }

    /// Disable input before the coordinator drains a preserved dictation. Keep its event pump
    /// alive until history has received the result.
    func prepareToQuit(_ completion: @escaping () -> Void) {
        eventTap?.stop()
        hotKeys?.invalidate()
        model?.coordinator.prepareToQuit(completion)
    }

    func shutdownGracefully() async {
        await model?.history.flush()
        await localAPI.stop()
        pump?.cancel()
        await supervisor.shutdownGracefully()
    }

    /// Emergency/final cleanup; the graceful path normally stopped everything already.
    func shutdown() {
        eventTap?.stop()
        hotKeys?.invalidate()
        pump?.cancel()
        supervisor.shutdown()
    }

    // MARK: Keyboard

    private func startKeyboard(shortcut: Shortcut) {
        let supervisor = self.supervisor
        let router = GestureRouter(
            fastStart: { record in
                // On the keyboard thread: write `record` to operator-native at once; when it does not
                // run yet, start it on the main thread, ahead of the gesture below.
                let line = (try? HelperLine.encode(NativeRequest.record(.init(record)))) ?? ""
                if supervisor.writeToRunningNative(line: line) { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        do { try supervisor.send(.native, line: line) } catch {
                            AppModel.shared.coordinator.handle(HelperEvent("error", engine: .native, [
                                "message": .string((error as? LocalizedError)?.errorDescription ?? "\(error)"),
                                "requestId": .string(record.requestID),
                            ]))
                        }
                    }
                }
            },
            fastStop: {
                // On the keyboard thread: stop the microphone now, not after the main actor.
                guard let line = try? HelperLine.encode(NativeRequest.stop) else { return false }
                return supervisor.writeToRunningNative(line: line)
            },
            deliver: { event in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let model = AppModel.shared
                        let hadRecording = model.coordinator.hasActiveRecording
                        model.coordinator.gesture(DictationGesture(event.gesture), requestId: event.requestID, stopSent: event.stopSent)
                        if let view = CommandActivity.view(after: model.coordinator, hadRecording: hadRecording) { model.settings.panelView = view }
                    }
                }
            },
            cue: { request in
                // On the keyboard thread; a helper that is not running has no recording to cue.
                if let line = try? HelperLine.encode(request) { _ = supervisor.writeToRunningNative(line: line) }
            })
        let hotKeys = HotKeys(router: router)
        let tap = EventTap(
            shortcut: shortcut, commandsEnabled: model?.settings.voiceCommands == true, hotKeys: hotKeys.state, router: router,
            onRecorded: { recorded in
                DispatchQueue.main.async { MainActor.assumeIsolated { AppModel.shared.shortcutRecorded(recorded) } }
            },
            onStatus: { status in
                DispatchQueue.main.async { MainActor.assumeIsolated { AppModel.shared.keyboardChanged(status) } }
            })
        self.router = router
        self.hotKeys = hotKeys
        eventTap = tap
        router.publish(ActivationSnapshot(AppModel.shared.coordinator.activation))
        try? hotKeys.apply(shortcut)
        tap.start()
        localAPI.service.setKeyboardProvider { [tap] in tap.status() }
    }

    /// Settings chose another shortcut. Throws when macOS refuses the key combination; the
    /// previous one then stays registered.
    func apply(_ shortcut: Shortcut) throws(HotKeyRegistrationError) {
        try hotKeys?.apply(shortcut)
        eventTap?.set(shortcut: shortcut)
    }

    func setCommandsEnabled(_ enabled: Bool) {
        eventTap?.set(commandsEnabled: enabled)
        if let model { router?.publish(ActivationSnapshot(model.coordinator.activation)) }
    }

    /// The recorder: the tap captures the next keys, the combination is unregistered meanwhile.
    func recordShortcut(_ active: Bool) {
        eventTap?.recordShortcut(active)
        hotKeys?.suspend(active)
    }

    /// The keyboard state now; stops a tap whose permission was revoked (Rust `keyboard::status`).
    func keyboardStatus() -> KeyboardStatus? { eventTap?.status() }

    /// `/status`, and the keys reserved for the dictation state (Rust `publish_status`).
    fileprivate func publish(_ status: DictationStatus) {
        board.publish(StatusSnapshot(status))
        hotKeys?.reserve(KeyReservation(status))
    }

    // MARK: Local API

    private func startLocalAPI() {
        let service = localAPI.service
        service.setHandler(CoordinatorControlHandler(board: board) { AppModel.shared.coordinator })
        if eventTap == nil {
            service.setKeyboardProvider {
                KeyboardStatus(accessibility: KeyboardPermissions.accessibility, inputMonitoring: KeyboardPermissions.inputMonitoring,
                               hotkey: false, secureInput: KeyboardPermissions.secureInput)
            }
        }
        let api = localAPI
        let port = paths.apiPort
        Task { @MainActor [weak model] in
            await api.start()
            if let port {
                do throws(ControlError) {
                    try await api.setPort(port)
                    try await api.setEnabled(true)
                } catch {
                    model?.localAPIError = error.message
                }
            }
            model?.localAPI = await api.status()
        }
    }

    func setLocalAPI(_ enabled: Bool) async throws(ControlError) -> LocalAPIStatus {
        try await localAPI.setEnabled(enabled)
        return await localAPI.status()
    }

    // MARK: Helpers

    func copy(_ text: String) { model?.coordinator.copy(text) }

    static func note(_ text: String) { FileHandle.standardError.write(Data("Operator: \(text)\n".utf8)) }
}
