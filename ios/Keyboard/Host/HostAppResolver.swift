import UIKit

/// Which app the keyboard is typing in, so the Operator app can send you straight back there after
/// starting the microphone. Ported from Dictus's HostAppResolver (github.com/getdictus/dictus-ios,
/// MIT), where the reasoning and device measurements are documented.
///
/// Private API, resolved by name at runtime: UIKit's keyboard arbiter (`_UIKeyboardArbiterClient`,
/// switched on by HostArbiterActivation.m) names the current client app with its process id. Its
/// bundle id can be stale, so the answer is never read directly: every reading goes into a pid →
/// bundle table, and the host is `table[_hostProcessIdentifier]`, which is never stale. A miss
/// costs only the manual swipe back. The table lives in memory only (pids are recycled).
/// Fine for the maintainer's own build; a risk for an App Store release.
@MainActor
enum HostAppResolver {
    private static var table: [Int: (bundleId: String, generation: Int)] = [:]
    private static var generation = 0

    /// On every keyboard appearance: a new generation (older readings no longer count), the arbiter
    /// switched on and connected, and a first reading.
    static func keyboardWillAppear() {
        generation += 1
        DictusHostArbiterActivation.activate()
        if let client = arbiterClient(), read("connection", from: client) == nil,
           client.responds(to: NSSelectorFromString("startConnection")) {
            _ = client.perform(NSSelectorFromString("startConnection"))
        }
        harvest()
    }

    /// Records what the arbiter says now (pid → bundle id).
    static func harvest() {
        guard let client = arbiterClient(), let state = read("currentClientState", from: client) as? NSObject,
              let bundleId = read("sourceBundleIdentifier", from: state) as? String, !bundleId.isEmpty,
              let pid = (read("processIdentifier", from: state) as? NSNumber)?.intValue, pid > 0 else { return }
        table[pid] = (bundleId, generation)
        if table.count > 64, let oldest = table.min(by: { $0.value.generation < $1.value.generation })?.key {
            table[oldest] = nil
        }
    }

    /// The host app's bundle id, or nil when it is not known for sure.
    static func currentHost(for controller: UIInputViewController) -> String? {
        harvest()
        guard let pid = (read("_hostProcessIdentifier", from: controller) as? NSNumber)?.intValue, pid > 0,
              let entry = table[pid], entry.generation == generation else { return nil }
        return entry.bundleId
    }

    private static func arbiterClient() -> NSObject? {
        for name in ["_UIKeyboardArbiterClient", "UIKeyboardArbiterClient"] {
            guard let cls = NSClassFromString(name) as AnyObject? else { continue }
            let selector = NSSelectorFromString("automaticSharedArbiterClient")
            guard cls.responds(to: selector) else { return nil }
            return cls.perform(selector)?.takeUnretainedValue() as? NSObject
        }
        return nil
    }

    /// Key-value reads guarded by `responds(to:)`: a missing key would raise an exception Swift
    /// cannot catch.
    private static func read(_ key: String, from object: NSObject) -> Any? {
        object.responds(to: NSSelectorFromString(key)) ? object.value(forKey: key) : nil
    }
}
