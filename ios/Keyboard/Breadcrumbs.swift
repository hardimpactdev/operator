import Foundation

/// Opt-in diagnostics in the extension's private caches directory.
enum Breadcrumbs {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "operator.keyboardDiagnostics") }
    private static let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    private static let url = cache?.appendingPathComponent("keyboard-diagnostics.txt")
    /// The process's memory footprint in MB (what iOS compares with the keyboard's limit).
    static var footprint: String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? String(format: "%.1f MB", Double(info.phys_footprint) / 1_048_576) : "?"
    }

    private static var memoryTimer: Timer?
    static var keystrokes = 0

    /// Logs the footprint every 2 s while the keyboard is visible (one timer per process).
    static func watchMemory() {
        memoryTimer?.invalidate()
        guard enabled else { return }
        memoryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            note("footprint \(footprint), \(keystrokes) keystrokes")
        }
    }

    static func stopWatchingMemory() {
        memoryTimer?.invalidate()
        memoryTimer = nil
    }

    static func note(_ message: @autoclosure () -> String) {
        guard enabled, let url else { return }
        let line = "\(Date().formatted(.iso8601.time(includingFractionalSeconds: true))) [\(footprint)] \(message())\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            // Bound the opt-in trace even when diagnostics stay enabled for days.
            if handle.seekToEndOfFile() >= 1_048_576 { handle.truncateFile(atOffset: 0) }
            handle.write(line.data(using: .utf8)!)
            try? handle.close()
        } else {
            try? line.data(using: .utf8)!.write(to: url)
        }
    }

    private static let retireLegacy: Void = {
        if let legacy = cache?.appendingPathComponent("keyboard-log.txt"), FileManager.default.fileExists(atPath: legacy.path) {
            try? FileManager.default.removeItem(at: legacy)
        }
    }()

    static func start() {
        _ = retireLegacy
        note("--- keyboard process start")
    }
}
