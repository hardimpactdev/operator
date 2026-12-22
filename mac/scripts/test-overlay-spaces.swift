import AppKit
import CoreGraphics
import Foundation

/// Two separate AppKit processes: a normal/full-screen host and a passive overlay.
/// This checks WindowServer visibility and foreground focus, not just the flags' values.
@main
struct OverlaySpacesCheck {
    static func main() {
        do { try run() } catch {
            fputs("Overlay Spaces test failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    @MainActor static func run() throws {
        let args = CommandLine.arguments
        let mode = args[1], root = URL(fileURLWithPath: args[2])
        func write(_ name: String, _ value: String) { try! value.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        func read(_ name: String) -> String { (try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8)) ?? "" }

        if mode != "check" {
            write(mode + "-pid", String(ProcessInfo.processInfo.processIdentifier))
            let app = NSApplication.shared
            app.setActivationPolicy(.regular)
            app.finishLaunching()
            let host = mode == "host"
            let window: NSWindow = host
                ? NSWindow(contentRect: NSRect(x: 200, y: 200, width: 640, height: 400), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
                : OverlayPanel()
            window.title = host ? "Operator overlay test host" : "Operator overlay test indicator"
            window.isReleasedWhenClosed = false
            window.backgroundColor = host ? .darkGray : .systemRed
            var shield: NSWindow?
            let field = NSTextField(string: "Paste target retains focus")
            if host {
                window.collectionBehavior = [.fullScreenPrimary]
                field.frame = NSRect(x: 20, y: 40, width: 400, height: 30)
                window.contentView?.addSubview(field)
                window.makeFirstResponder(field)
                window.makeKeyAndOrderFront(nil)
                app.activate()
            } else {
                let history = MenuBarPanel()
                let behavior: NSWindow.CollectionBehavior = [
                    .canJoinAllSpaces, .stationary, .ignoresCycle,
                    .fullScreenAuxiliary, .canJoinAllApplications,
                ]
                guard window.level.rawValue == Int(CGWindowLevelForKey(.maximumWindow)),
                      history.level.rawValue == 25,
                      !window.canBecomeKey, !window.canBecomeMain,
                      window.styleMask.contains(.nonactivatingPanel),
                      window.ignoresMouseEvents, !window.hidesOnDeactivate,
                      window.collectionBehavior == behavior,
                      history.collectionBehavior == behavior else {
                    throw NSError(domain: "OverlaySpaces", code: 3, userInfo: [NSLocalizedDescriptionKey: "Native panel configuration changed"])
                }
                write("overlay-config", "maximum \(window.level.rawValue); history 25; passive; collection behavior preserved")
            }
            write(mode + "-window", String(window.windowNumber))
            var last = ""
            let entered = NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { _ in MainActor.assumeIsolated { write("host-phase", "fullscreen") } }
            let exited = NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { _ in MainActor.assumeIsolated { write("host-phase", "normal") } }
            write(mode + "-phase", "normal")
            let timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated {
                let command = read(mode + "-command")
                guard command != last else { return }
                last = command
                switch command {
                case "show":
                    if let screen = NSScreen.main {
                        window.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - 74, y: screen.visibleFrame.minY + 12))
                    }
                    window.orderFrontRegardless()
                case "hide": window.orderOut(nil)
                case "inspect":
                    write("host-focus", window.isKeyWindow && window.firstResponder === field.currentEditor() ? "retained" : "lost")
                case let command where command == "shield" || command.hasPrefix("shield:"):
                    let level = command.split(separator: ":").last.flatMap { Int($0) } ?? 1002
                    let cover = NSWindow(contentRect: NSScreen.main!.frame, styleMask: .borderless, backing: .buffered, defer: false)
                    cover.title = "Overlay test obstruction (\(level))"
                    cover.level = NSWindow.Level(rawValue: level)
                    cover.backgroundColor = .systemBlue
                    cover.isReleasedWhenClosed = false
                    cover.orderFrontRegardless()
                    shield = cover
                    write("shield-window", String(cover.windowNumber))
                case "unshield": shield?.orderOut(nil); shield = nil
                case "fullscreen", "normal": window.toggleFullScreen(nil)
                case "quit":
                    if window.styleMask.contains(.fullScreen) {
                        window.toggleFullScreen(nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { app.terminate(nil) }
                    } else { app.terminate(nil) }
                default: break
                }
                }
            }
            withExtendedLifetime((window, timer, entered, exited)) { app.run() }
            return
        }

        let previous = NSWorkspace.shared.frontmostApplication
        var children: [Process] = []
        defer {
            write("overlay-command", "quit")
            write("host-command", "quit")
            let until = Date().addingTimeInterval(5)
            while children.contains(where: \.isRunning), Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
            for child in children where child.isRunning { child.terminate() }
            previous?.activate(options: [])
        }
        func start(_ mode: String) throws -> Process {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            child.arguments = (mode == "overlay" ? ["-g"] : []) + ["-n", "-W", "-a", root.appendingPathComponent(mode + ".app").path, "--args", mode, root.path]
            try child.run()
            children.append(child)
            return child
        }
        func wait(_ label: String, _ condition: () -> Bool) throws {
            let until = Date().addingTimeInterval(15)
            while !condition(), Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            guard condition() else { throw NSError(domain: "OverlaySpaces", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(label); host window=\(read("host-window")), pid=\(read("host-pid")), front=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1)"]) }
        }
        func onScreen(_ number: Int) -> Bool {
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            return windows.contains { ($0[kCGWindowNumber as String] as? Int) == number }
        }
        _ = try start("host")
        try wait("host window not ready") { !read("host-window").isEmpty && Int32(read("host-pid")) == NSWorkspace.shared.frontmostApplication?.processIdentifier }
        let hostPID = Int32(read("host-pid"))!
        _ = try start("overlay")
        try wait("overlay window not ready") { !read("overlay-window").isEmpty }
        let indicator = Int(read("overlay-window"))!
        func show(_ label: String) throws {
            write("overlay-command", "show")
            try wait(label + ": overlay not on screen") { onScreen(indicator) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == hostPID else {
                throw NSError(domain: "OverlaySpaces", code: 2, userInfo: [NSLocalizedDescriptionKey: label + ": overlay took focus"])
            }
            write("host-focus", "")
            write("host-command", "inspect")
            try wait(label + ": paste target lost key/editor focus") { read("host-focus") == "retained" }
            print(label + ": visible; host retained focus")
        }
        try show("Normal Space")
        print("Configuration: " + read("overlay-config"))
        let maximum = Int(CGWindowLevelForKey(.maximumWindow))
        for level in [1002, 1005, 1100, maximum - 1] {
            write("shield-window", "")
            write("host-command", "shield:\(level)")
            try wait("level \(level) window not ready") { !read("shield-window").isEmpty }
            let shield = Int(read("shield-window"))!
            try wait("overlay did not stay above level \(level)") {
                let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
                guard let overlayIndex = windows.firstIndex(where: { $0[kCGWindowNumber as String] as? Int == indicator }),
                      let shieldIndex = windows.firstIndex(where: { $0[kCGWindowNumber as String] as? Int == shield }) else { return false }
                return overlayIndex < shieldIndex && windows[overlayIndex][kCGWindowLayer as String] as? Int == maximum && windows[shieldIndex][kCGWindowLayer as String] as? Int == level
            }
            try show("Above another process's level \(level) window")
            write("host-command", "unshield")
            try wait("level \(level) window did not hide") { !onScreen(shield) }
        }
        write("overlay-command", "hide")
        try wait("overlay did not hide") { !onScreen(indicator) }
        write("host-command", "fullscreen")
        try wait("host did not enter full screen") { read("host-phase") == "fullscreen" }
        try show("Other app's full-screen Space")
        write("host-command", "normal")
        try wait("host did not leave full screen") { read("host-phase") == "normal" }
        try wait("visible overlay lost after switching Spaces") { onScreen(indicator) }
        print("Space transition: overlay stayed visible")
    }
}
