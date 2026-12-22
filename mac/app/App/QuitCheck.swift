#if DEBUG
import AppKit
import OperatorCore

/// App-level regression driver. Only active with an isolated debug data folder and a check folder.
/// The script sends the real Apple Event; keyboard checks use AppKit's key-equivalent dispatch.
@MainActor enum QuitCheck {
    static func start(panel: MenuBarPanelController?) {
        let env = ProcessInfo.processInfo.environment
        guard env["OPERATOR_DATA_FOLDER"] != nil, let folder = env["OPERATOR_QUIT_CHECK"] else { return }
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        Task { @MainActor in
            let model = AppModel.shared
            while model.coordinator.status != .ready {
                try? await Task.sleep(for: .milliseconds(50))
            }
            if env["OPERATOR_QUIT_WINDOW"] == "hidden" { model.window?.performClose(nil) }
            if env["OPERATOR_QUIT_WINDOW"] == "panel" {
                try? Data().write(to: directory.appendingPathComponent("open-panel"))
                while panel?.isOpen != true { try? await Task.sleep(for: .milliseconds(50)) }
                precondition(!(panel?.window is MenuBarPanel), "Quit must use the system menu-bar host")
            }
            if let seconds = env["OPERATOR_QUIT_RECORD_SECONDS"].flatMap(Double.init), seconds > 0 {
                _ = model.coordinator.control(.start, paste: false)
                while model.coordinator.status == .arming { try? await Task.sleep(for: .milliseconds(20)) }
                guard model.coordinator.status == .recording else { return }
                try? await Task.sleep(for: .seconds(seconds))
            }
            let ready: [String: Any] = ["pid": ProcessInfo.processInfo.processIdentifier,
                "native": model.services?.supervisor.pid(.native) ?? 0,
                "speech": model.services?.supervisor.pid(.speech) ?? 0]
            try? JSONSerialization.data(withJSONObject: ready).write(to: directory.appendingPathComponent("ready.json"))
            if env["OPERATOR_QUIT_STALL"] == "1", let pid = model.services?.supervisor.pid(.native) {
                kill(pid, SIGSTOP)
                // A paused helper cannot drain stdin. Exposes an unbounded main-actor pipe write.
                try? model.services?.supervisor.send(.native, line: String(repeating: " ", count: 262_144) + "{}")
            }
            while !FileManager.default.fileExists(atPath: directory.appendingPathComponent("request").path) {
                try? await Task.sleep(for: .milliseconds(10))
            }
            let action = (try? String(contentsOf: directory.appendingPathComponent("request"), encoding: .utf8)) ?? ""
            // Match a menu/button event, outside a Swift task. AppKit's terminateLater runs a
            // nested event loop; calling terminate inside a task would hold that task's executor.
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: action == "panel-command-q" ? (panel?.window.windowNumber ?? 0) : 0, context: nil,
                        characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12)!
                    if action == "command-q" {
                        _ = NSApp.mainMenu?.performKeyEquivalent(with: event)
                    } else if action == "panel-command-q" {
                        NSApp.sendEvent(event)
                    } else if action == "panel-quit" {
                        panel?.quitForCheck?()
                    }
                }
            }
        }
    }
}
#endif
