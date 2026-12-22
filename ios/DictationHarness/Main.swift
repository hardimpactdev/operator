import SwiftUI

/// Unit-test host. No app singleton or fake dictation driver competes for Darwin signals.
@main
struct DictationHarnessApp: App {
    var body: some Scene { WindowGroup { Text("Dictation lifecycle tests") } }
}
