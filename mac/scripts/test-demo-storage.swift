import Foundation

@main enum DemoStorageProbe {
    static func main() {
        do { try check() } catch { DemoStorage.fail("Isolation probe failed: \(error)") }
    }
    static func check() throws {
        DemoStorage.bootstrap()
        DemoStorage.require(DemoStorage.enabled, "Demo not enabled")
        let data = DemoStorage.data
        try FileManager.default.createDirectory(at: data.appending(path: "state"), withIntermediateDirectories: true)
        // Exercise each disk destination, including Foundation/AppKit's implicit defaults.
        try Data("demo commands".utf8).write(to: data.appending(path: "state/commands.json"))
        try Data("demo control".utf8).write(to: data.appending(path: "control.json"))
        UserDefaults.standard.set("demo", forKey: "OperatorDemoIsolationProbe")
        UserDefaults.standard.synchronize()
        DemoStorage.defaults.set("demo", forKey: "OperatorDemoIsolationProbe")
        DemoStorage.defaults.synchronize()
        DemoStorage.require(DemoStorage.defaults.string(forKey: "OperatorDemoIsolationProbe") == "demo", "Suite write failed")
        DemoStorage.require(Bundle.main.bundleIdentifier == DemoStorage.suite + ".process", "Process identity not isolated")
        DemoStorage.require(UserDefaults.standard.persistentDomain(forName: DemoStorage.suite + ".process")?["OperatorDemoIsolationProbe"] as? String == "demo", "Standard defaults not isolated")
        print("isolated: \(DemoStorage.home.path), suite: \(DemoStorage.suite)")
        DemoStorage.cleanUp()
        DemoStorage.require(!FileManager.default.fileExists(atPath: data.path), "Cleanup failed")
    }
}
