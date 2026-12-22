#if DEBUG
import AppKit
import SwiftUI
import DesignKit
import OperatorCore

/// Debug builds only: shows the recording overlay or the menu-bar panel with made-up data, for
/// UI checks and snapshots. Reads and writes none of Operator's data.
///
///   OPERATOR_UI_PANELS=<scene>         overlay-recording, overlay-processing, overlay-caption,
///                                   overlay-cycle (recording, processing, hidden, again),
///                                   panel, panel-commands, panel-live (the real menu-bar item;
///                                   a click opens the panel)
///   OPERATOR_UI_APPEARANCE=light|dark  the appearance (default: the system's)
///   OPERATOR_UI_PANEL_SWITCHES=<n>    timed model-driven switches for Instruments (not input latency)
///   OPERATOR_UI_FIXTURE_COPIES=<n>    repeat public histories for a longer scroll/performance check
///   OPERATOR_UI_CAPTION=<words>        overlay-caption's words
///   OPERATOR_UI_BACKDROP=0|light|dark  no backdrop window behind the scene, or one in the other
///                                   appearance (a dark page under a light-mode overlay)
///
/// A neutral backdrop window sits behind the scene, so glass and material have something to show.
/// The demo prints `PANELS_DEMO_RECT x,y,w,h` (screencapture -R coordinates) once it settles.
/// Call `PanelsDemo.start()` from `applicationDidFinishLaunching`; it returns false when
/// OPERATOR_UI_PANELS is not set.
@MainActor
enum PanelsDemo {
    private static var overlay: OverlayController?
    private static var panel: MenuBarPanelController?
    private static var backdrop: NSWindow?
    private static var timer: Timer?
    private static var backdropScheme: ColorScheme?
    static var captureBounds: [String: CGRect] = [:]
    static var copiedText: String?
    private static var copyConfirmed = false

    static func copyFeedback(_ copied: Bool) {
        guard ProcessInfo.processInfo.environment["OPERATOR_UI_PANEL_COPY_PROBE"] == "1" else { return }
        copyConfirmed = copied
        print("PANEL_COPY_STATE \(copied) uptime=\(ProcessInfo.processInfo.systemUptime)")
        fflush(stdout)
    }

    static var snapshotWindow: NSWindow? { panel?.window ?? overlay?.window }

    static var scene: String? { ProcessInfo.processInfo.environment["OPERATOR_UI_PANELS"] }

    @discardableResult
    static func start() -> Bool {
        guard let scene else { return false }
        let environment = ProcessInfo.processInfo.environment
        if let appearance = environment["OPERATOR_UI_APPEARANCE"] {
            NSApp.appearance = NSAppearance(named: appearance == "light" ? .aqua : .darkAqua)
        }
        let showsBackdrop = !MacDemo.snapshotting && environment["OPERATOR_UI_BACKDROP"] != "0"
        backdropScheme = switch environment["OPERATOR_UI_BACKDROP"] {
        case "light": .light
        case "dark": .dark
        default: nil
        }
        if scene.hasPrefix("overlay") {
            startOverlay(scene, backdrop: showsBackdrop)
        } else {
            startPanel(commands: scene == "panel-commands", live: scene == "panel-live", backdrop: showsBackdrop)
        }
        return true
    }

    // MARK: Overlay

    private static func startOverlay(_ scene: String, backdrop showsBackdrop: Bool) {
        let controller = OverlayController()
        overlay = controller
        var machine = OverlayMachine()
        switch scene {
        case "overlay-processing":
            _ = machine.feedback("transcribing", now: now())
        case "overlay-caption":
            _ = machine.feedback("recording", now: now())
            _ = machine.streamText(ProcessInfo.processInfo.environment["OPERATOR_UI_CAPTION"] ?? "So the plan for tomorrow is to finish the recording overlay first, then the menu-bar panel, and to check both on a full-screen Space before lunch.")
        default:
            _ = machine.feedback("recording", now: now())
        }
        controller.apply(machine.state)
        var step = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated {
                if scene == "overlay-cycle" {
                    // 3 s recording, 1.5 s processing, 1 s hidden.
                    step += 1
                    switch step % 275 {
                    case 0: _ = machine.feedback("recording", now: now())
                    case 150: _ = machine.feedback("transcribing", now: now())
                    case 225: _ = machine.feedback("complete", now: now())
                    default: break
                    }
                }
                _ = machine.level(speechLikeLevel(), bands: [])
                controller.apply(machine.state)
            }
        }
        // The pill's window sits 12 points above the visible frame's bottom; the scene is the
        // window's own bottom edge up, 150 points wider on each side.
        let window = controller.window.frame
        let rect = NSRect(x: window.minX - 150, y: window.minY, width: window.width + 300, height: window.height + 100)
        if showsBackdrop { showBackdrop(rect) }
        report(after: 1.2) { rect }
    }

    // MARK: Menu-bar panel

    private static func startPanel(commands: Bool, live: Bool, backdrop showsBackdrop: Bool) {
        let controller = live ? OperatorApp.menuBarPanel : MenuBarPanelController(
            actions: .init(openApp: { print("panel: Open Operator") },
                           openSettings: { print("panel: Settings") },
                           quit: { NSApp.terminate(nil) }),
            statusItem: live && !MacDemo.snapshotting) { tab, query in
                if tab == .commands { CommandFeed(model: AppModel.shared, compact: true, query: query) }
                else { TranscriptListView(runs: AppModel.shared.history.dictations, query: query, fadesBottom: false, topPadding: 0, separatesRows: true, review: AppModel.shared.review,
                                               faults: AppModel.shared.history.faults, markCorrect: AppModel.shared.markCorrect, copy: AppModel.shared.copy) }
            }
        controller.model.showsCommands = true
        controller.model.tab = commands ? .commands : .transcriptions
        if let query = ProcessInfo.processInfo.environment["OPERATOR_UI_PANEL_SEARCH"] {
            controller.model.searching = true
            controller.model.query = query
        }
        panel = controller
        if live {
            TranscriptReviewProbe.start(controller)
            if environmentSwitchCount > 0 {
                Task { @MainActor in
                    while !controller.isOpen { try? await Task.sleep(for: .milliseconds(50)) }
                    measurePanel(controller, live: true, backdrop: showsBackdrop)
                }
            }
            return
        }
        controller.open()
        measurePanel(controller, live: false, backdrop: showsBackdrop)
    }

    private static func measurePanel(_ controller: MenuBarPanelController, live: Bool, backdrop showsBackdrop: Bool) {
        if !live, let screen = controller.window.screen {
            // Keep desktop captures on screen and independent of the pointer position.
            let area = screen.visibleFrame
            controller.window.setFrameOrigin(NSPoint(x: area.midX - controller.window.frame.width / 2,
                                                     y: area.midY - controller.window.frame.height / 2))
        }
        let frame = controller.window.frame
        if showsBackdrop { showBackdrop(frame.insetBy(dx: -60, dy: -40)) }
        report(after: 1.2) { frame.insetBy(dx: -40, dy: -32) }
        if environmentCopyProbe {
            NSApp.activate(ignoringOtherApps: true)
            controller.window.makeKeyAndOrderFront(nil)
            probeCopy(controller)
        }
        if environmentSwitchCount > 0 {
            Task { @MainActor in
                // Leave opening, lazy row creation and icon decoding out of the switch interval.
                try? await Task.sleep(for: .seconds(5))
                DemoStorage.require(controller.isOpen, "Profile panel is not visible")
                print("PANEL_PROFILE_BEGIN visible=\(controller.isOpen) transcripts=\(AppModel.shared.history.dictations.count) commands=\(AppModel.shared.commands.history.runs.count)")
                for index in 0..<environmentSwitchCount {
                    DemoStorage.require(controller.isOpen, "Profile panel closed during the trace")
                    controller.model.tab = controller.model.tab == .transcriptions ? .commands : .transcriptions
                    print("PANEL_PROFILE_SWITCH \(index) \(controller.model.tab.rawValue) uptime=\(ProcessInfo.processInfo.systemUptime)")
                    fflush(stdout)
                    try? await Task.sleep(for: .milliseconds(600))
                }
                print("PANEL_PROFILE_END")
                fflush(stdout)
            }
        }
    }

    private static var environmentSwitchCount: Int {
        min(200, max(0, ProcessInfo.processInfo.environment["OPERATOR_UI_PANEL_SWITCHES"].flatMap(Int.init) ?? 0))
    }

    private static var environmentCopyProbe: Bool {
        ProcessInfo.processInfo.environment["OPERATOR_UI_PANEL_COPY_PROBE"] == "1"
    }

    /// Send real mouse events only to this fixture window; no system Accessibility grant.
    private static func probeCopy(_ controller: MenuBarPanelController) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            guard let row = captureBounds.filter({ $0.key.hasPrefix("transcription-") })
                .min(by: { $0.value.minY < $1.value.minY })?.value else {
                DemoStorage.require(false, "No transcript copy target"); return
            }
            let pasteboard = NSPasteboard.general
            let previous = (pasteboard.pasteboardItems ?? []).map { item in
                item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
            }
            defer {
                pasteboard.clearContents()
                pasteboard.writeObjects(previous.map { values in
                    let item = NSPasteboardItem()
                    for (type, data) in values { item.setData(data, forType: type) }
                    return item
                })
            }
            let window = controller.window
            let point = NSPoint(x: row.midX,
                                y: window.frame.height - row.minY - Kit.rowInset - 6)
            for index in 1...2 {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: index, clickCount: 1, pressure: 1) else { return }
                    window.sendEvent(event)
                }
                print("PANEL_COPY_CLICK \(index) uptime=\(ProcessInfo.processInfo.systemUptime)")
                fflush(stdout)
                try? await Task.sleep(for: .seconds(0.8))
                DemoStorage.require(copyConfirmed, "Copy checkmark missing or reset before latest click's 1.2 seconds")
                DemoStorage.require(copiedText != nil && pasteboard.string(forType: .string) == copiedText,
                                    "Copy did not reach the clipboard")
            }
            try? await Task.sleep(for: .seconds(0.7))
            DemoStorage.require(!copyConfirmed, "Copy checkmark did not reset")
            if ProcessInfo.processInfo.environment["OPERATOR_UI_LONG_TRANSCRIPT"] == "1" {
                DemoStorage.require(copiedText?.hasSuffix("Seventh line is copied as well.") == true,
                                    "Copy omitted text beyond the five-line preview")
                print("PANEL_COPY_FULL_TRANSCRIPT_PASS includes_seventh_line=true")
            }
            print("PANEL_COPY_PROBE_PASS clipboard_matches=true same_row_timer_restarts=true")
            fflush(stdout)
        }
    }

    // MARK: Shared

    /// A plain page behind the scene, in the window's own colours, with a few lines of text.
    private static func showBackdrop(_ rect: NSRect) {
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // Above other apps' windows, below the panels (level 25).
        window.level = .floating
        window.hasShadow = false
        if let backdropScheme {
            window.appearance = NSAppearance(named: backdropScheme == .dark ? .darkAqua : .aqua)
        }
        window.contentView = NSHostingView(rootView: Backdrop())
        window.orderFrontRegardless()
        backdrop = window
    }

    /// Prints the capture rectangle in screencapture's top-left coordinates.
    private static func report(after delay: TimeInterval, _ rect: @escaping @MainActor () -> NSRect) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            let r = rect()
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            print("PANELS_DEMO_RECT \(Int(r.minX)),\(Int(top - r.maxY)),\(Int(r.width)),\(Int(r.height))")
            fflush(stdout)
        }
    }

    private static func now() -> Double { Date().timeIntervalSince1970 }

    /// A made-up microphone level that rises and falls like speech (as MacDemo's).
    private static func speechLikeLevel() -> Double {
        let t = Date.timeIntervalSinceReferenceDate
        let syllables = abs(sin(t * 9.3)) * (0.6 + 0.4 * sin(t * 4.1 + 0.7))
        let phrase = 0.7 + 0.3 * sin(t * 1.7 + 1.1)
        return 0.02 + 0.09 * syllables * phrase
    }
}

private struct Backdrop: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Meeting notes").font(.kitHeading)
            ForEach(0..<9, id: \.self) { line in
                Text("The overlay sits on top of whatever the user is writing in, so it must stay legible over text like this line \(line + 1).")
                    .font(.kitBody)
                    .foregroundStyle(line.isMultiple(of: 3) ? .primary : .secondary)
            }
            HStack(spacing: 8) {
                ForEach([Color.blue, .orange, .green, .pink], id: \.self) { colour in
                    RoundedRectangle(cornerRadius: 6).fill(colour.gradient).frame(height: 40)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.kitContent)
    }
}

#endif
