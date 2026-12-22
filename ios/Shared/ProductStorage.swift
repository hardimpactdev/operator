import Darwin
import Foundation

/// Signing failures must stop a capture with an exit code, never a Swift trap/crash dialog.
enum ProductStorage {
    static func directory(resolve: () -> URL?) -> URL {
        guard let directory = resolve() else {
            fail("The app-group container is unavailable. Build with its app-group entitlement.")
        }
        return directory
    }

    static func defaults(resolve: () -> UserDefaults?) -> UserDefaults {
        guard let defaults = resolve() else { fail("The shared defaults suite is unavailable.") }
        return defaults
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data("Operator storage: \(message)\n".utf8))
        exit(1)
    }
}
