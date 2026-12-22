import Foundation
import OperatorCore
import Synchronization

/// The apps installed in the user, local, system and Cryptex applications folders (three folders
/// deep), by bundle ID and name (port of navigation.rs `installed`, without the voice-command
/// aliases): icons for transcript rows and Dictionary words, and the Dictionary's app chooser.
/// Operator itself, background-only apps and symbolic links are left out; the first copy of an ID
/// wins. The list is kept for five minutes.
public final class InstalledApps: Sendable {
    public struct App: Sendable, Hashable, Identifiable {
        public var id: String
        public var name: String
        public var path: URL
        public var ref: AppRef { AppRef(id: id, name: name) }
    }

    public static let shared = InstalledApps()
    public static let cacheSeconds: Double = 300

    private let roots: [URL]
    private let cache = Mutex<(time: Double, apps: [App])?>(nil)

    public init(roots: [URL]? = nil) {
        self.roots = roots ?? Self.defaultRoots
    }

    static var defaultRoots: [URL] {
        [
            FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications", directoryHint: .isDirectory),
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            // Safari in /Applications is a symlink into the OS Cryptex. Scan its real
            // location while still refusing directory symlinks (and their cycles).
            URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications", isDirectory: true),
        ]
    }

    /// Sorted by name, case-insensitively. Scans the folders when the list is older than five
    /// minutes; call it off the main thread.
    public func list(now: Double = ProcessInfo.processInfo.systemUptime) -> [App] {
        if let cached = cache.withLock({ $0 }), now - cached.time < Self.cacheSeconds { return cached.apps }
        var apps: [App] = []
        var seen = Set<String>()
        for root in roots { Self.scan(root, depth: 0, into: &apps, seen: &seen) }
        apps.sort { $0.name.lowercased() < $1.name.lowercased() }
        cache.withLock { $0 = (now, apps) }
        return apps
    }

    /// The app with this bundle ID, if it is installed.
    public func app(id: String) -> App? { list().first { $0.id == id } }

    static func scan(_ root: URL, depth: Int, into apps: inout [App], seen: inout Set<String>) {
        guard depth <= 3, let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]) else { return }
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let values = try? entry.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if values?.isSymbolicLink ?? true { continue }
            if entry.pathExtension == "app" {
                guard let app = app(at: entry), !seen.contains(app.id) else { continue }
                seen.insert(app.id)
                apps.append(app)
            } else if values?.isDirectory == true {
                scan(entry, depth: depth + 1, into: &apps, seen: &seen)
            }
        }
    }

    static func app(at path: URL) -> App? {
        guard let data = try? Data(contentsOf: path.appending(path: "Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let id = info["CFBundleIdentifier"] as? String, !id.isEmpty, !id.hasPrefix(ProductIdentity.bundleID),
              info["LSBackgroundOnly"] as? Bool != true else { return nil }
        let name = [info["CFBundleDisplayName"], info["CFBundleName"]].compactMap { $0 as? String }.first { !$0.isEmpty }
            ?? path.deletingPathExtension().lastPathComponent
        return App(id: id, name: name, path: path)
    }
}
