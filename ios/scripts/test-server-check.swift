import SwiftUI

/// Runs the production check with ATS copied from a supplied built keyboard bundle.
@main
struct Probe: App {
    var body: some Scene {
        WindowGroup {
            Color.clear.task { @MainActor in
                UserDefaults.standard.set(true, forKey: "operator.keyboardDiagnostics")
                let port = ProcessInfo.processInfo.arguments[1]
                let base = "http://127.0.0.1.nip.io:\(port)"
                var results: [[String: Any]] = []
                for (name, addresses) in [
                    ("ok", "\(base)/200?secret=do-not-log"),
                    ("unhealthy", "\(base)/503"),
                    ("not200", "\(base)/204"),
                    ("refused", "http://127.0.0.1.nip.io:1?secret=do-not-log"),
                    ("fallback", "\(base)/503,\(base)/200"),
                    ("empty", "")
                ] {
                    var messages: [String] = []
                    let reachable = await ServerCheck.reachable(addresses: addresses) {
                        messages.append($0)
                        Breadcrumbs.note($0)
                    }
                    results.append(["name": name, "reachable": reachable, "diagnostics": messages])
                }
                let output = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("results.json")
                try! JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys]).write(to: output)
            }
        }
    }
}
