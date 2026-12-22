import SwiftUI
import AppKit
import DesignKit

@main
enum OperatorMain {
    @MainActor static func main() {
        #if DEBUG
        DemoStorage.bootstrap()
        if MacDemo.snapshotting {
            _ = NSApplication.shared
            MacDemo.configure(AppModel.shared)
            MacDemo.renderSnapshot()
            NSApp.run()
            return
        }
        #endif
        OperatorApp.main()
    }
}

struct OperatorApp: App {
    @NSApplicationDelegateAdaptor(OperatorAppDelegate.self) private var delegate
    @State private var model = AppModel.shared
    @State private var panelModel = Self.menuBarPanel.model

    static let menuBarPanel = MenuBarPanelController(actions: .init(
        openApp: { AppModel.shared.showWindow() },
        openSettings: { AppModel.shared.show(.settings) },
        quit: { NSApp.terminate(nil) },
        restartForUpdate: { AppModel.shared.restartForUpdate() })) { tab, query in
            if tab == .commands { CommandFeed(model: AppModel.shared, compact: true, query: query) }
            else { PanelTranscripts(model: AppModel.shared, query: query) }
        }

    private var showsMenuBarItem: Bool {
        #if DEBUG
        !MacDemo.snapshotting && (!MacDemo.enabled || PanelsDemo.scene == "panel-live")
        #else
        true
        #endif
    }

    var body: some Scene {
        Window("Operator", id: "main") {
            OperatorWindow(model: model)
                #if DEBUG
                .defaultAppStorage(DemoStorage.enabled ? DemoStorage.defaults : .standard)
                #endif
                .frame(minWidth: Kit.windowMinSize.width, minHeight: Kit.windowMinSize.height)
                .ignoresSafeArea()
                .background(KitWindowChrome { window in
                    model.window = window
                    HideOnClose.install(on: window)
                    #if DEBUG
                    MacDemo.attach(window: window)
                    #endif
                })
        }
        .windowStyle(.hiddenTitleBar)
        .windowBackgroundDragBehavior(.enabled)
        .windowResizability(.contentMinSize)
        .defaultSize(Kit.windowSize)
        #if DEBUG
        .defaultLaunchBehavior(MacDemo.snapshotting || PanelsDemo.scene != nil ? .suppressed : .presented)
        #else
        .defaultLaunchBehavior(.presented)
        #endif
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { model.show(.settings) }
                    .keyboardShortcut(",", modifiers: .command)
            }
        }
        MenuBarExtra(isInserted: .constant(showsMenuBarItem)) {
            Self.menuBarPanel.view
        } label: {
            if let image = OperatorMenuBarIcon.image(recording: panelModel.recording) {
                Image(nsImage: image).accessibilityLabel(panelModel.recording ? "Operator: recording" : "Operator")
            }
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor final class OperatorAppDelegate: NSObject, NSApplicationDelegate {
    /// The menu-bar item and its transcription panel, and the recording pill (App/Panels).
    private var menuBarPanel: MenuBarPanelController?
    private var overlay: OverlayController?
    private var quitting = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Process-only visual QA override. Never writes preferences or changes macOS appearance.
        if let appearance = ProcessInfo.processInfo.environment["OPERATOR_UI_APPEARANCE"],
           ["light", "dark"].contains(appearance) {
            NSApp.appearance = NSAppearance(named: appearance == "light" ? .aqua : .darkAqua)
        }
        #if DEBUG
        MacDemo.configure(AppModel.shared)
        #endif
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if MacDemo.snapshotting {
            MacDemo.renderSnapshot()
            return
        }
        if PanelsDemo.start() || MacDemo.enabled { return }
        #endif
        // A helper that exits must not end Operator on a write to its closed pipe.
        signal(SIGPIPE, SIG_IGN)
        // LaunchServices brought the Dock app forward at launch; a menu-bar-only app must ask, and
        // cooperative activation is refused when the launching app is not frontmost.
        NSApp.activate(ignoringOtherApps: true)
        let model = AppModel.shared
        model.updater.start()
        model.services?.start()
        let overlay = OverlayController()
        overlay.follow { AppModel.shared.coordinator.overlay }
        model.coordinator.onLevel = { [weak overlay] state in overlay?.level(state) }
        self.overlay = overlay
        menuBarPanel = OperatorApp.menuBarPanel
        menuBarPanel?.followRecording { AppModel.shared.coordinator.overlay.phase == .recording }
        menuBarPanel?.followUpdateState {
            let m = AppModel.shared
            return (m.updater.availableUpdate, m.updater.restarting, m.isDictationActive)
        }
        #if DEBUG
        QuitCheck.start(panel: menuBarPanel)
        #endif
        menuBarPanel?.onOpen = { [weak self, weak model] in
            guard let model, let panel = self?.menuBarPanel else { return }
            panel.model.showsCommands = model.settings.voiceCommands
            panel.model.tab = model.settings.panelView == .commands ? .commands : .transcriptions
        }
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            let id = (note.object as? NSWindow).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                if let window = AppModel.shared.window, id == ObjectIdentifier(window) { AppModel.shared.windowBecameKey() }
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let services = AppModel.shared.services else { return .terminateNow }
        guard !quitting else { return .terminateLater }
        quitting = true
        services.prepareToQuit {
            Task { @MainActor in
                await services.shutdownGracefully()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.updater.stop()
        AppModel.shared.services?.shutdown()
        #if DEBUG
        DemoStorage.cleanUp()
        #endif
    }

    // Closing the window hides it; Operator keeps running in the menu bar.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { AppModel.shared.showWindow() }
        return true
    }
}

/// The menu-bar panel's Transcriptions view: the same feed as the main window.
private struct PanelTranscripts: View {
    @Bindable var model: AppModel
    var query: String
    var body: some View {
        TranscriptListView(runs: model.history.dictations, query: query, shortcut: model.shortcut, fadesBottom: false, topPadding: 0, separatesRows: true, review: model.review,
                           faults: model.history.faults, markCorrect: model.markCorrect, copy: model.copy)
    }
}

/// Closing the main window hides it instead, so it comes back as it was (page, size, place).
/// SwiftUI owns the window's delegate; this one answers `windowShouldClose` and hands every other
/// message to SwiftUI's.
@MainActor final class HideOnClose: NSObject, NSWindowDelegate {
    private static var installed: [ObjectIdentifier: HideOnClose] = [:]
    // Read by the Objective-C runtime from any context; set once on the main thread.
    nonisolated(unsafe) private weak var original: NSWindowDelegate?

    static func install(on window: NSWindow) {
        let key = ObjectIdentifier(window)
        guard installed[key] == nil else { return }
        let proxy = HideOnClose()
        proxy.original = window.delegate
        installed[key] = proxy
        window.delegate = proxy
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (original?.responds(to: selector) ?? false)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        if let original, original.responds(to: selector) { return original }
        return super.forwardingTarget(for: selector)
    }
}
