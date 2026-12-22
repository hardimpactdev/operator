import Foundation

@main struct StorageCheck {
    static func main() {
        switch CommandLine.arguments.dropFirst().first {
        case "missing-group":
            _ = ProductStorage.directory { nil }
        case "missing-defaults":
            _ = ProductStorage.defaults { nil }
        default:
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            guard ProductStorage.directory(resolve: { temporary }) == temporary else { exit(1) }
            let suite = "operator-storage-test-" + UUID().uuidString
            let defaults = ProductStorage.defaults { UserDefaults(suiteName: suite) }
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set("isolated", forKey: "probe")
            guard defaults.string(forKey: "probe") == "isolated" else { exit(1) }
            print("Storage resolution passed")
        }
    }
}
