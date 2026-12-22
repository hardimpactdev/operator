import AppKit
import Foundation

// LaunchServices gives the app its own TCC responsibility instead of inheriting
// the terminal/editor. Wait until the app exits.
let bundle = URL(fileURLWithPath: CommandLine.arguments[1])
let config = NSWorkspace.OpenConfiguration()
config.createsNewApplicationInstance = true
config.activates = true
config.arguments = Array(CommandLine.arguments.dropFirst(2))
NSWorkspace.shared.openApplication(at: bundle, configuration: config) { app, error in
    guard let app else {
        fputs("Could not launch Operator: \(error?.localizedDescription ?? "unknown error")\n", stderr)
        exit(1)
    }
    Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
        if app.isTerminated { exit(0) }
    }
}
RunLoop.main.run()
