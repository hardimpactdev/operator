#if DEBUG
import Foundation

/// Process-wide isolation established before SwiftUI/AppKit or AppModel is initialized.
/// A disposable bundle identity isolates AppKit's standard defaults as well as SwiftUI's suite.
enum DemoStorage {
    static var enabled: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["OPERATOR_UI_DEMO"] == "1" || env["OPERATOR_UI_SNAPSHOT"] != nil || env["OPERATOR_UI_PANELS"] != nil
    }

    static var home: URL {
        guard let path = ProcessInfo.processInfo.environment["OPERATOR_DEMO_HOME"] else {
            fail("Demo storage must be bootstrapped before use")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
    static var data: URL { home.appending(path: "data", directoryHint: .isDirectory) }
    static var suite: String { "com.nckrtl.operator.demo.\(home.lastPathComponent)" }
    static var defaults: UserDefaults {
        guard let defaults = UserDefaults(suiteName: suite) else { fail("Cannot open demo defaults suite") }
        return defaults
    }

    static func require(_ condition: Bool, _ message: String) {
        if !condition { fail(message) }
    }

    static func fail(_ message: String) -> Never {
        try? FileHandle.standardError.write(contentsOf: Data("demo: \(message)\n".utf8))
        exit(1)
    }

    static func bootstrap() {
        guard enabled else { return }
        let env = ProcessInfo.processInfo.environment
        if let root = env["OPERATOR_DEMO_HOME"], env["CFFIXED_USER_HOME"] == root, env["HOME"] == root {
            require(FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath() == home.resolvingSymlinksInPath(), "Demo home is not isolated")
            require(Bundle.main.bundleIdentifier == suite + ".process", "Demo process defaults are not isolated")
            return
        }
        // Re-exec: changing HOME after Foundation initializes is too late for preferences.
        // `temporaryDirectory` ignores TMPDIR, which a CI job sets to a folder it deletes.
        let temporary = env["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) } ?? FileManager.default.temporaryDirectory
        let root = temporary.appending(path: "operator-demo-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: root.appending(path: "Library/Preferences"),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { fail("Cannot isolate demo storage: \(error)") }
        let bundle = root.appending(path: "Operator Demo.app")
        let sourceExecutable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let executable = bundle.appending(path: "Contents/MacOS/\(sourceExecutable.lastPathComponent)")
        do {
            try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: sourceExecutable, to: executable)
            // Xcode Debug builds put the implementation in an adjacent .debug.dylib.
            for library in try FileManager.default.contentsOfDirectory(at: sourceExecutable.deletingLastPathComponent(), includingPropertiesForKeys: nil)
                where library.pathExtension == "dylib" {
                try FileManager.default.copyItem(at: library, to: executable.deletingLastPathComponent().appending(path: library.lastPathComponent))
            }
            var info = Bundle.main.infoDictionary ?? [:]
            info["CFBundleIdentifier"] = "com.nckrtl.operator.demo.\(root.lastPathComponent).process"
            info["CFBundleExecutable"] = sourceExecutable.lastPathComponent
            info["CFBundleName"] = "Operator"
            info["CFBundlePackageType"] = "APPL"
            let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try plist.write(to: bundle.appending(path: "Contents/Info.plist"))
            if let resources = Bundle.main.resourceURL {
                try FileManager.default.createSymbolicLink(at: bundle.appending(path: "Contents/Resources"), withDestinationURL: resources)
            }
        } catch { fail("Cannot create isolated demo bundle: \(error)") }
        // The copied Developer ID signature seals the original Info.plist. A new process
        // identity invalidates it, and AMFI kills the re-exec. Sign only this disposable,
        // helper-free demo bundle ad hoc; the original app and its identity stay intact.
        let signer = Process()
        signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signer.arguments = ["--force", "--sign", "-", bundle.path]
        signer.standardOutput = FileHandle.nullDevice
        do { try signer.run(); signer.waitUntilExit() }
        catch { fail("Cannot sign isolated demo bundle: \(error)") }
        require(signer.terminationStatus == 0, "Cannot sign isolated demo bundle")
        setenv("OPERATOR_DEMO_HOME", root.path, 1)
        setenv("HOME", root.path, 1)
        setenv("CFFIXED_USER_HOME", root.path, 1)
        setenv("OPERATOR_DATA_FOLDER", root.appending(path: "data").path, 1)
        setenv("OPERATOR_NO_KEYBOARD", "1", 1)
        let arguments = ([executable.path] + CommandLine.arguments.dropFirst()).map { strdup($0) } + [nil]
        arguments.withUnsafeBufferPointer { _ = execv(arguments[0]!, $0.baseAddress!) }
        fail("Cannot re-exec isolated demo: \(errno)")
    }

    static func cleanUp() {
        guard enabled else { return }
        defaults.removePersistentDomain(forName: suite)
        UserDefaults.standard.removePersistentDomain(forName: suite + ".process")
        UserDefaults.standard.synchronize()
        defaults.synchronize()
        try? FileManager.default.removeItem(at: home)
    }
}
#endif
