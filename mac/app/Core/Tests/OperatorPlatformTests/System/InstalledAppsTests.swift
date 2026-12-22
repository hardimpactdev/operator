import Foundation
import Testing
@testable import OperatorPlatform

@Suite("Installed apps")
struct InstalledAppsTests {
    func app(_ root: URL, _ path: String, _ info: [String: Any]) throws {
        let contents = root.appending(path: "\(path)/Contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try data.write(to: contents.appending(path: "Info.plist"))
    }

    @Test func scans_the_folders_like_navigation_rs() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "operator-apps-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        try app(root, "Zed.app", ["CFBundleIdentifier": "dev.zed.Zed", "CFBundleName": "Zed"])
        try app(root, "Utilities/Mail Helper.app", ["CFBundleIdentifier": "com.apple.mail", "CFBundleDisplayName": "Mail"])
        try app(root, "Operator.app", ["CFBundleIdentifier": "com.nckrtl.operator", "CFBundleName": "Operator"])
        try app(root, "Agent.app", ["CFBundleIdentifier": "com.example.agent", "LSBackgroundOnly": true])
        try app(root, "Zz Zed.app", ["CFBundleIdentifier": "dev.zed.Zed", "CFBundleName": "Zed copy"])
        try app(root, "Nameless.app", ["CFBundleIdentifier": "com.example.nameless"])
        try FileManager.default.createSymbolicLink(at: root.appending(path: "Link.app"), withDestinationURL: root.appending(path: "Zed.app"))
        let apps = InstalledApps(roots: [root]).list()
        #expect(apps.map(\.id) == ["com.apple.mail", "com.example.nameless", "dev.zed.Zed"])
        #expect(apps.map(\.name) == ["Mail", "Nameless", "Zed"])
        #expect(apps.last?.path.lastPathComponent == "Zed.app")
    }

    @Test func finds_safari_in_the_system_cryptex_without_following_symlinks() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "operator-apps-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        // Mirror the actual macOS layout, using the production search roots under a fixture root.
        let roots = InstalledApps.defaultRoots.dropFirst().map { root.appending(path: $0.path) }
        let local = try #require(roots.first)
        let cryptex = root.appending(path: "System/Cryptexes/App/System/Applications")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try app(cryptex, "Safari.app", ["CFBundleIdentifier": "com.apple.Safari", "CFBundleName": "Safari"])
        try FileManager.default.createSymbolicLink(at: local.appending(path: "Safari.app"),
                                                 withDestinationURL: cryptex.appending(path: "Safari.app"))
        #expect(InstalledApps(roots: [local]).list().isEmpty)
        let safari = try #require(InstalledApps(roots: roots).app(id: "com.apple.Safari"))
        #expect(safari.name == "Safari")
        #expect(safari.path.resolvingSymlinksInPath().path == cryptex.appending(path: "Safari.app").resolvingSymlinksInPath().path)
    }

    @Test func the_list_is_kept_for_five_minutes() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "operator-apps-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let installed = InstalledApps(roots: [root])
        try app(root, "A.app", ["CFBundleIdentifier": "com.example.a", "CFBundleName": "A"])
        #expect(installed.list(now: 0).count == 1)
        try app(root, "B.app", ["CFBundleIdentifier": "com.example.b", "CFBundleName": "B"])
        #expect(installed.list(now: 299).count == 1)
        #expect(installed.list(now: 301).count == 2)
    }
}
